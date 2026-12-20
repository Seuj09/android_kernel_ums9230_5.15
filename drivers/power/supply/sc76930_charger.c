// SPDX-License-Identifier: GPL-2.0-only
/*
 * SC76930 18W I2C Switching Battery Charger Driver for Unisoc UMS9230 (Infinix Hot 40i X6528/X6528B)
 *
 * Clean Linux 5.15 GKI implementation matching the SC76930 register map and
 * Unisoc sprd-charger-manager / sc27xx-fgu power_supply interface.
 */

#include <linux/delay.h>
#include <linux/extcon.h>
#include <linux/gpio/consumer.h>
#include <linux/i2c.h>
#include <linux/interrupt.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/of_gpio.h>
#include <linux/of_platform.h>
#include <linux/power_supply.h>
#include <linux/pulsecore.h>
#include <linux/regmap.h>
#include <linux/regulator/driver.h>
#include <linux/regulator/machine.h>
#include <linux/regulator/of_regulator.h>
#include <linux/slab.h>
#include <linux/usb/phy.h>
#include <linux/workqueue.h>

/* SC76930 register map (I2C 7-bit address 0x6a) */
#define SC76930_REG_00		0x00 /* EN_HIZ[7], OTG_EN[6], CHG_EN[5], IINLIM[4:0] */
#define SC76930_REG_01		0x01 /* WDT_RST[7], ICHG[5:0] (60 mA step) */
#define SC76930_REG_02		0x02 /* VREG[7:1] (3856 mV + 10 mV step) */
#define SC76930_REG_03		0x03 /* DEV_ID / STATUS */
#define SC76930_REG_04		0x04 /* RESET/WDT/OTG_LIM/misc */
#define SC76930_REG_07		0x07 /* VINDPM[5:0] */
#define SC76930_REG_08		0x08 /* ITERM[3:0] */
#define SC76930_REG_0C		0x0c /* trim/enable */
#define SC76930_REG_0D		0x0d /* trim/enable */
#define SC76930_REG_NUM		16

#define SC76930_HIZ_MASK	BIT(7)
#define SC76930_OTG_EN_MASK	BIT(6)
#define SC76930_CHG_EN_MASK	BIT(5)
#define SC76930_IINLIM_MASK	GENMASK(4, 0)

#define SC76930_WDT_RST_MASK	BIT(7)
#define SC76930_ICHG_MASK	GENMASK(5, 0)

#define SC76930_VREG_MASK	GENMASK(7, 1)
#define SC76930_VREG_SHIFT	1
#define SC76930_VREG_BASE_MV	3856
#define SC76930_VREG_STEP_MV	10

#define SC76930_IINLIM_BASE_MA	100
#define SC76930_IINLIM_STEP_MA	100
#define SC76930_IINLIM_MAX_MA	3000

#define SC76930_ICHG_STEP_MA	60
#define SC76930_ICHG_MAX_MA	3780

#define SC76930_VINDPM_MASK	GENMASK(5, 0)
#define SC76930_ITERM_MASK	GENMASK(3, 0)

#define SC76930_WDT_FEED_MS	15000
#define SC76930_OTG_FEED_MS	500

struct sc76930_charger_info {
	struct i2c_client *client;
	struct device *dev;
	struct usb_phy *usb_phy;
	struct notifier_block usb_notify;
	struct power_supply *psy_usb;
	struct power_supply_charge_current cur;
	struct work_struct work;
	struct delayed_work wdt_work;
	struct delayed_work otg_work;
	struct mutex lock;
	struct regmap *pmic;
	struct regulator_dev *otg_rdev;
	u32 charger_detect;
	u32 charger_pd;
	u32 charger_pd_mask;
	int chg_en_gpio;
	bool charging;
	bool bypass_charging;
	bool otg_enabled;
	u32 limit_ua;
	u32 ichg_ua;
	u32 vreg_uv;
};

static enum power_supply_usb_type sc76930_usb_types[] = {
	POWER_SUPPLY_USB_TYPE_UNKNOWN,
	POWER_SUPPLY_USB_TYPE_SDP,
	POWER_SUPPLY_USB_TYPE_DCP,
	POWER_SUPPLY_USB_TYPE_CDP,
	POWER_SUPPLY_USB_TYPE_C,
	POWER_SUPPLY_USB_TYPE_PD,
	POWER_SUPPLY_USB_TYPE_PD_DRP,
	POWER_SUPPLY_USB_TYPE_APPLE_BRICK_ID,
};

static enum power_supply_property sc76930_usb_props[] = {
	POWER_SUPPLY_PROP_STATUS,
	POWER_SUPPLY_PROP_CHARGE_TYPE,
	POWER_SUPPLY_PROP_PRESENT,
	POWER_SUPPLY_PROP_ONLINE,
	POWER_SUPPLY_PROP_HEALTH,
	POWER_SUPPLY_PROP_USB_TYPE,
	POWER_SUPPLY_PROP_CONSTANT_CHARGE_CURRENT,
	POWER_SUPPLY_PROP_CONSTANT_CHARGE_CURRENT_MAX,
	POWER_SUPPLY_PROP_INPUT_CURRENT_LIMIT,
	POWER_SUPPLY_PROP_CONSTANT_CHARGE_VOLTAGE,
	POWER_SUPPLY_PROP_CONSTANT_CHARGE_VOLTAGE_MAX,
	POWER_SUPPLY_PROP_CHARGE_TERM_CURRENT,
	POWER_SUPPLY_PROP_CALIBRATE,
};

static int sc76930_read(struct sc76930_charger_info *info, u8 reg, u8 *data)
{
	int ret;

	ret = i2c_smbus_read_byte_data(info->client, reg);
	if (ret < 0) {
		dev_err(info->dev, "sc76930 failed to read reg 0x%02x (%d)\n", reg, ret);
		return ret;
	}
	*data = (u8)ret;
	return 0;
}

static int sc76930_write(struct sc76930_charger_info *info, u8 reg, u8 data)
{
	int ret;

	ret = i2c_smbus_write_byte_data(info->client, reg, data);
	if (ret < 0)
		dev_err(info->dev, "sc76930 failed to write reg 0x%02x=0x%02x (%d)\n",
			reg, data, ret);
	return ret;
}

static int sc76930_update_bits(struct sc76930_charger_info *info, u8 reg,
			       u8 mask, u8 val)
{
	u8 tmp = 0;
	int ret;

	ret = sc76930_read(info, reg, &tmp);
	if (ret)
		return ret;

	tmp &= ~mask;
	tmp |= (val & mask);
	return sc76930_write(info, reg, tmp);
}

static int sc76930_kick_wdt(struct sc76930_charger_info *info)
{
	return sc76930_update_bits(info, SC76930_REG_01,
				   SC76930_WDT_RST_MASK, SC76930_WDT_RST_MASK);
}

static int sc76930_set_ichg(struct sc76930_charger_info *info, u32 ua)
{
	u32 ma = clamp_t(u32, ua / 1000, 0, SC76930_ICHG_MAX_MA);
	u8 val = min_t(u32, ma / SC76930_ICHG_STEP_MA, SC76930_ICHG_MASK);
	int ret;

	ret = sc76930_update_bits(info, SC76930_REG_01, SC76930_ICHG_MASK, val);
	if (!ret)
		info->ichg_ua = val * SC76930_ICHG_STEP_MA * 1000U;
	return ret;
}

static int sc76930_get_ichg(struct sc76930_charger_info *info, u32 *ua)
{
	u8 reg_val = 0;
	int ret;

	ret = sc76930_read(info, SC76930_REG_01, &reg_val);
	if (ret)
		return ret;
	*ua = (u32)(reg_val & SC76930_ICHG_MASK) * SC76930_ICHG_STEP_MA * 1000U;
	return 0;
}

static int sc76930_set_iinlim(struct sc76930_charger_info *info, u32 ua)
{
	u32 ma = clamp_t(u32, ua / 1000, SC76930_IINLIM_BASE_MA, SC76930_IINLIM_MAX_MA);
	u8 val = min_t(u32, (ma - SC76930_IINLIM_BASE_MA) / SC76930_IINLIM_STEP_MA,
		       SC76930_IINLIM_MASK);
	int ret;

	ret = sc76930_update_bits(info, SC76930_REG_00, SC76930_IINLIM_MASK, val);
	if (!ret)
		info->limit_ua = (SC76930_IINLIM_BASE_MA + val * SC76930_IINLIM_STEP_MA) * 1000U;
	return ret;
}

static int sc76930_get_iinlim(struct sc76930_charger_info *info, u32 *ua)
{
	u8 reg_val = 0;
	int ret;

	ret = sc76930_read(info, SC76930_REG_00, &reg_val);
	if (ret)
		return ret;
	*ua = (SC76930_IINLIM_BASE_MA +
	       (u32)(reg_val & SC76930_IINLIM_MASK) * SC76930_IINLIM_STEP_MA) * 1000U;
	return 0;
}

static int sc76930_set_vreg(struct sc76930_charger_info *info, u32 uv)
{
	u32 mv = uv / 1000;
	u8 val;
	int ret;

	if (mv < SC76930_VREG_BASE_MV)
		mv = SC76930_VREG_BASE_MV;
	val = min_t(u32, (mv - SC76930_VREG_BASE_MV) / SC76930_VREG_STEP_MV, 0x7f);

	ret = sc76930_update_bits(info, SC76930_REG_02, SC76930_VREG_MASK,
				  val << SC76930_VREG_SHIFT);
	if (!ret)
		info->vreg_uv = (SC76930_VREG_BASE_MV + val * SC76930_VREG_STEP_MV) * 1000U;
	return ret;
}

static int sc76930_get_vreg(struct sc76930_charger_info *info, u32 *uv)
{
	u8 reg_val = 0;
	int ret;

	ret = sc76930_read(info, SC76930_REG_02, &reg_val);
	if (ret)
		return ret;
	*uv = (SC76930_VREG_BASE_MV +
	       ((u32)(reg_val & SC76930_VREG_MASK) >> SC76930_VREG_SHIFT) *
	       SC76930_VREG_STEP_MV) * 1000U;
	return 0;
}

static int sc76930_set_charging(struct sc76930_charger_info *info, bool enable)
{
	int ret;

	if (enable && info->bypass_charging) {
		/* Hardware Bypass Charging: USB powers VSYS (EN_HIZ=0), battery paused (CHG_EN=0) */
		sc76930_update_bits(info, SC76930_REG_00, SC76930_HIZ_MASK, 0);
		sc76930_update_bits(info, SC76930_REG_00, SC76930_CHG_EN_MASK, 0);
		if (gpio_is_valid(info->chg_en_gpio))
			gpio_set_value_cansleep(info->chg_en_gpio, 1);
		info->charging = false;
		sc76930_kick_wdt(info);
		schedule_delayed_work(&info->wdt_work, msecs_to_jiffies(SC76930_WDT_FEED_MS));
		return 0;
	}

	if (enable) {
		/* Clear HiZ, apply SC76930 enable trim registers, assert CHG_EN */
		sc76930_update_bits(info, SC76930_REG_00, SC76930_HIZ_MASK, 0);
		sc76930_update_bits(info, SC76930_REG_0C, 0x38, 0x28);
		sc76930_update_bits(info, SC76930_REG_0C, 0x07, 0x05);
		sc76930_update_bits(info, SC76930_REG_0D, 0x07, 0x07);
	}

	ret = sc76930_update_bits(info, SC76930_REG_00, SC76930_CHG_EN_MASK,
				  enable ? SC76930_CHG_EN_MASK : 0);
	if (ret)
		return ret;

	if (gpio_is_valid(info->chg_en_gpio))
		gpio_set_value_cansleep(info->chg_en_gpio, enable ? 0 : 1);

	if (info->pmic && info->charger_pd_mask)
		regmap_update_bits(info->pmic, info->charger_pd,
				   info->charger_pd_mask,
				   enable ? 0 : info->charger_pd_mask);

	info->charging = enable;
	if (enable) {
		sc76930_kick_wdt(info);
		schedule_delayed_work(&info->wdt_work, msecs_to_jiffies(SC76930_WDT_FEED_MS));
	} else {
		cancel_delayed_work(&info->wdt_work);
	}
	return 0;
}

static int sc76930_hw_init(struct sc76930_charger_info *info)
{
	struct power_supply_battery_info bat_info = { };
	u32 vreg_uv = 4400000;
	int ret;

	if (!power_supply_get_battery_info(info->psy_usb, &bat_info)) {
		if (bat_info.constant_charge_voltage_max_uv > 0)
			vreg_uv = bat_info.constant_charge_voltage_max_uv;
		power_supply_put_battery_info(info->psy_usb, &bat_info);
	}

	sc76930_update_bits(info, SC76930_REG_04, 0x20, 0x00);
	sc76930_kick_wdt(info);
	ret = sc76930_set_vreg(info, vreg_uv);
	if (ret)
		return ret;
	sc76930_update_bits(info, SC76930_REG_07, SC76930_VINDPM_MASK, 0x07);
	sc76930_update_bits(info, SC76930_REG_00, SC76930_IINLIM_MASK, 0x04);
	sc76930_update_bits(info, SC76930_REG_04, 0x80, 0x00);
	return 0;
}

static void sc76930_wdt_work(struct work_struct *work)
{
	struct sc76930_charger_info *info =
		container_of(work, struct sc76930_charger_info, wdt_work.work);
	bool present;

	mutex_lock(&info->lock);
	present = info->usb_phy && (info->usb_phy->chg_state == USB_CHARGER_PRESENT);
	if (info->charging || (info->bypass_charging && present)) {
		sc76930_kick_wdt(info);
		schedule_delayed_work(&info->wdt_work, msecs_to_jiffies(SC76930_WDT_FEED_MS));
	}
	mutex_unlock(&info->lock);
}

static int sc76930_set_bypass_charging(void *data, bool enable)
{
	struct sc76930_charger_info *info = data;
	bool present;

	mutex_lock(&info->lock);
	info->bypass_charging = enable;
	present = info->usb_phy && (info->usb_phy->chg_state == USB_CHARGER_PRESENT);
	if (present && !info->otg_enabled)
		sc76930_set_charging(info, true);
	mutex_unlock(&info->lock);

	if (info->psy_usb)
		power_supply_changed(info->psy_usb);
	return 0;
}

static void sc76930_otg_work(struct work_struct *work)
{
	struct sc76930_charger_info *info =
		container_of(work, struct sc76930_charger_info, otg_work.work);

	mutex_lock(&info->lock);
	if (info->otg_enabled) {
		sc76930_kick_wdt(info);
		schedule_delayed_work(&info->otg_work, msecs_to_jiffies(SC76930_OTG_FEED_MS));
	}
	mutex_unlock(&info->lock);
}

static void sc76930_charger_work(struct work_struct *work)
{
	struct sc76930_charger_info *info =
		container_of(work, struct sc76930_charger_info, work);
	bool present = false;
	u32 limit_ua = 500000, ichg_ua = 500000;

	mutex_lock(&info->lock);
	if (info->usb_phy)
		present = (info->usb_phy->chg_state == USB_CHARGER_PRESENT);

	if (present && !info->otg_enabled) {
		switch (info->usb_phy->chg_type) {
		case DCP_TYPE:
			limit_ua = 2000000;
			ichg_ua = 2000000;
			break;
		case CDP_TYPE:
			limit_ua = 1500000;
			ichg_ua = 1500000;
			break;
		case SDP_TYPE:
		default:
			limit_ua = 500000;
			ichg_ua = 500000;
			break;
		}
		sc76930_set_iinlim(info, limit_ua);
		sc76930_set_ichg(info, ichg_ua);
		sc76930_set_charging(info, true);
	} else {
		sc76930_set_charging(info, false);
	}
	mutex_unlock(&info->lock);

	power_supply_changed(info->psy_usb);
}

static int sc76930_usb_change(struct notifier_block *nb,
			      unsigned long limit, void *data)
{
	struct sc76930_charger_info *info =
		container_of(nb, struct sc76930_charger_info, usb_notify);

	schedule_work(&info->work);
	return NOTIFY_OK;
}

static int sc76930_enable_otg(struct regulator_dev *rdev)
{
	struct sc76930_charger_info *info = rdev_get_drvdata(rdev);
	int ret;

	mutex_lock(&info->lock);
	sc76930_update_bits(info, SC76930_REG_00, SC76930_HIZ_MASK, 0);
	sc76930_update_bits(info, SC76930_REG_04, 0x10, 0x00);
	ret = sc76930_update_bits(info, SC76930_REG_00,
				  SC76930_OTG_EN_MASK, SC76930_OTG_EN_MASK);
	if (!ret) {
		info->otg_enabled = true;
		schedule_delayed_work(&info->otg_work, msecs_to_jiffies(SC76930_OTG_FEED_MS));
	}
	mutex_unlock(&info->lock);
	return ret;
}

static int sc76930_disable_otg(struct regulator_dev *rdev)
{
	struct sc76930_charger_info *info = rdev_get_drvdata(rdev);
	int ret;

	mutex_lock(&info->lock);
	ret = sc76930_update_bits(info, SC76930_REG_00, SC76930_OTG_EN_MASK, 0);
	info->otg_enabled = false;
	cancel_delayed_work(&info->otg_work);
	mutex_unlock(&info->lock);
	return ret;
}

static int sc76930_vbus_is_enabled(struct regulator_dev *rdev)
{
	struct sc76930_charger_info *info = rdev_get_drvdata(rdev);
	u8 val = 0;
	int ret;

	mutex_lock(&info->lock);
	ret = sc76930_read(info, SC76930_REG_00, &val);
	mutex_unlock(&info->lock);
	if (ret)
		return ret;
	return !!(val & SC76930_OTG_EN_MASK);
}

static const struct regulator_ops sc76930_vbus_ops = {
	.enable = sc76930_enable_otg,
	.disable = sc76930_disable_otg,
	.is_enabled = sc76930_vbus_is_enabled,
};

static const struct regulator_desc sc76930_vbus_desc = {
	.name = "otg-vbus",
	.of_match = "otg-vbus",
	.type = REGULATOR_VOLTAGE,
	.owner = THIS_MODULE,
	.ops = &sc76930_vbus_ops,
	.fixed_uV = 5000000,
	.n_voltages = 1,
};

static int sc76930_get_property(struct power_supply *psy,
				enum power_supply_property psp,
				union power_supply_propval *val)
{
	struct sc76930_charger_info *info = power_supply_get_drvdata(psy);
	u32 tmp = 0;
	bool present;
	int ret = 0;

	mutex_lock(&info->lock);
	present = info->usb_phy && (info->usb_phy->chg_state == USB_CHARGER_PRESENT);

	switch (psp) {
	case POWER_SUPPLY_PROP_STATUS:
		if (info->charging && present)
			val->intval = POWER_SUPPLY_STATUS_CHARGING;
		else if (present)
			val->intval = POWER_SUPPLY_STATUS_NOT_CHARGING;
		else
			val->intval = POWER_SUPPLY_STATUS_DISCHARGING;
		break;
	case POWER_SUPPLY_PROP_CHARGE_TYPE:
		val->intval = info->charging ? POWER_SUPPLY_CHARGE_TYPE_FAST :
					       POWER_SUPPLY_CHARGE_TYPE_NONE;
		break;
	case POWER_SUPPLY_PROP_PRESENT:
	case POWER_SUPPLY_PROP_ONLINE:
		val->intval = present ? 1 : 0;
		break;
	case POWER_SUPPLY_PROP_HEALTH:
		val->intval = POWER_SUPPLY_HEALTH_GOOD;
		break;
	case POWER_SUPPLY_PROP_CONSTANT_CHARGE_CURRENT:
		if (!info->charging) {
			val->intval = 0;
		} else if (!sc76930_get_ichg(info, &tmp)) {
			val->intval = tmp;
		} else {
			val->intval = info->ichg_ua;
		}
		break;
	case POWER_SUPPLY_PROP_CONSTANT_CHARGE_CURRENT_MAX:
		val->intval = 2800000;
		break;
	case POWER_SUPPLY_PROP_INPUT_CURRENT_LIMIT:
		if (!info->charging) {
			val->intval = 0;
		} else if (!sc76930_get_iinlim(info, &tmp)) {
			val->intval = tmp;
		} else {
			val->intval = info->limit_ua;
		}
		break;
	case POWER_SUPPLY_PROP_CONSTANT_CHARGE_VOLTAGE:
	case POWER_SUPPLY_PROP_CONSTANT_CHARGE_VOLTAGE_MAX:
		if (!sc76930_get_vreg(info, &tmp))
			val->intval = tmp;
		else
			val->intval = info->vreg_uv ?: 4400000;
		break;
	case POWER_SUPPLY_PROP_CHARGE_TERM_CURRENT:
		val->intval = 200000;
		break;
	case POWER_SUPPLY_PROP_CALIBRATE:
		val->intval = info->charging ? 1 : 0;
		break;
	case POWER_SUPPLY_PROP_USB_TYPE:
		if (!info->usb_phy) {
			val->intval = POWER_SUPPLY_USB_TYPE_UNKNOWN;
		} else {
			switch (info->usb_phy->chg_type) {
			case SDP_TYPE:
				val->intval = POWER_SUPPLY_USB_TYPE_SDP;
				break;
			case DCP_TYPE:
				val->intval = POWER_SUPPLY_USB_TYPE_DCP;
				break;
			case CDP_TYPE:
				val->intval = POWER_SUPPLY_USB_TYPE_CDP;
				break;
			default:
				val->intval = POWER_SUPPLY_USB_TYPE_UNKNOWN;
				break;
			}
		}
		break;
	default:
		ret = -EINVAL;
		break;
	}
	mutex_unlock(&info->lock);
	return ret;
}

static int sc76930_set_property(struct power_supply *psy,
				enum power_supply_property psp,
				const union power_supply_propval *val)
{
	struct sc76930_charger_info *info = power_supply_get_drvdata(psy);
	int ret = 0;

	mutex_lock(&info->lock);
	switch (psp) {
	case POWER_SUPPLY_PROP_CONSTANT_CHARGE_CURRENT:
		ret = sc76930_set_ichg(info, val->intval);
		break;
	case POWER_SUPPLY_PROP_INPUT_CURRENT_LIMIT:
		ret = sc76930_set_iinlim(info, val->intval);
		break;
	case POWER_SUPPLY_PROP_CONSTANT_CHARGE_VOLTAGE:
	case POWER_SUPPLY_PROP_CONSTANT_CHARGE_VOLTAGE_MAX:
		ret = sc76930_set_vreg(info, val->intval);
		break;
	case POWER_SUPPLY_PROP_STATUS:
		if (val->intval == POWER_SUPPLY_STATUS_CHARGING)
			ret = sc76930_set_charging(info, true);
		else if (val->intval == POWER_SUPPLY_STATUS_NOT_CHARGING ||
			 val->intval == POWER_SUPPLY_STATUS_DISCHARGING)
			ret = sc76930_set_charging(info, false);
		break;
	case POWER_SUPPLY_PROP_CALIBRATE:
		ret = sc76930_set_charging(info, val->intval != 0);
		break;
	case POWER_SUPPLY_PROP_CHARGE_TERM_CURRENT:
		ret = sc76930_update_bits(info, SC76930_REG_08, SC76930_ITERM_MASK, 0x02);
		break;
	default:
		ret = -EINVAL;
		break;
	}
	mutex_unlock(&info->lock);
	return ret;
}

static int sc76930_property_is_writeable(struct power_supply *psy,
					 enum power_supply_property psp)
{
	switch (psp) {
	case POWER_SUPPLY_PROP_STATUS:
	case POWER_SUPPLY_PROP_CONSTANT_CHARGE_CURRENT:
	case POWER_SUPPLY_PROP_INPUT_CURRENT_LIMIT:
	case POWER_SUPPLY_PROP_CONSTANT_CHARGE_VOLTAGE:
	case POWER_SUPPLY_PROP_CONSTANT_CHARGE_VOLTAGE_MAX:
	case POWER_SUPPLY_PROP_CHARGE_TERM_CURRENT:
	case POWER_SUPPLY_PROP_CALIBRATE:
		return 1;
	default:
		return 0;
	}
}

static const struct power_supply_desc sc76930_charger_desc = {
	.name = "sc76930_chg",
	.type = POWER_SUPPLY_TYPE_USB,
	.properties = sc76930_usb_props,
	.num_properties = ARRAY_SIZE(sc76930_usb_props),
	.get_property = sc76930_get_property,
	.set_property = sc76930_set_property,
	.property_is_writeable = sc76930_property_is_writeable,
	.usb_types = sc76930_usb_types,
	.num_usb_types = ARRAY_SIZE(sc76930_usb_types),
};

static int sc76930_charger_probe(struct i2c_client *client,
				 const struct i2c_device_id *id)
{
	struct device *dev = &client->dev;
	struct device_node *np = dev->of_node;
	struct sc76930_charger_info *info;
	struct power_supply_config psy_cfg = { };
	struct regulator_config rcfg = { };
	u8 dev_id = 0;
	int ret;

	info = devm_kzalloc(dev, sizeof(*info), GFP_KERNEL);
	if (!info)
		return -ENOMEM;

	info->client = client;
	info->dev = dev;
	info->chg_en_gpio = -EINVAL;
	mutex_init(&info->lock);
	INIT_WORK(&info->work, sc76930_charger_work);
	INIT_DELAYED_WORK(&info->wdt_work, sc76930_wdt_work);
	INIT_DELAYED_WORK(&info->otg_work, sc76930_otg_work);
	i2c_set_clientdata(client, info);

	/* Probe I2C presence */
	ret = sc76930_read(info, SC76930_REG_03, &dev_id);
	if (ret) {
		dev_err(dev, "sc76930 not responding on I2C (%d)\n", ret);
		return ret;
	}
	dev_info(dev, "sc76930 detected dev_id=0x%02x\n", dev_id);

	info->usb_phy = devm_usb_get_phy_by_phandle(dev, "phys", 0);
	if (IS_ERR(info->usb_phy)) {
		ret = PTR_ERR(info->usb_phy);
		if (ret == -EPROBE_DEFER)
			return ret;
		dev_warn(dev, "failed to get usb_phy (%d), continuing\n", ret);
		info->usb_phy = NULL;
	}

	info->chg_en_gpio = of_get_named_gpio(np, "charge,chg-enable-gpio", 0);
	if (gpio_is_valid(info->chg_en_gpio)) {
		ret = devm_gpio_request_one(dev, info->chg_en_gpio,
					    GPIOF_OUT_INIT_LOW, "sc76930_chg_en");
		if (ret) {
			dev_warn(dev, "failed to request chg-enable-gpio %d (%d)\n",
				 info->chg_en_gpio, ret);
			info->chg_en_gpio = -EINVAL;
		}
	}

	psy_cfg.drv_data = info;
	psy_cfg.of_node = np;
	info->psy_usb = devm_power_supply_register(dev, &sc76930_charger_desc, &psy_cfg);
	if (IS_ERR(info->psy_usb)) {
		dev_err(dev, "failed to register sc76930 power_supply\n");
		return PTR_ERR(info->psy_usb);
	}

	rcfg.dev = dev;
	rcfg.driver_data = info;
	info->otg_rdev = devm_regulator_register(dev, &sc76930_vbus_desc, &rcfg);
	if (IS_ERR(info->otg_rdev))
		dev_warn(dev, "failed to register otg-vbus regulator (%ld)\n",
			 PTR_ERR(info->otg_rdev));

	ret = sc76930_hw_init(info);
	if (ret)
		dev_warn(dev, "sc76930 hw_init returned %d\n", ret);

	if (info->usb_phy) {
		info->usb_notify.notifier_call = sc76930_usb_change;
		ret = usb_register_notifier(info->usb_phy, &info->usb_notify);
		if (ret)
			dev_warn(dev, "failed to register usb notifier (%d)\n", ret);
		schedule_work(&info->work);
	}

	pulsecore_register_bypass_charging_cb(sc76930_set_bypass_charging, info);

	return 0;
}

static int sc76930_charger_remove(struct i2c_client *client)
{
	struct sc76930_charger_info *info = i2c_get_clientdata(client);

	pulsecore_unregister_bypass_charging_cb(info);
	if (info->usb_phy)
		usb_unregister_notifier(info->usb_phy, &info->usb_notify);
	cancel_work_sync(&info->work);
	cancel_delayed_work_sync(&info->wdt_work);
	cancel_delayed_work_sync(&info->otg_work);
	return 0;
}

static const struct i2c_device_id sc76930_i2c_id[] = {
	{ "sc76930_chg", 0 },
	{ }
};
MODULE_DEVICE_TABLE(i2c, sc76930_i2c_id);

static const struct of_device_id sc76930_of_match[] = {
	{ .compatible = "sc76930_chg" },
	{ }
};
MODULE_DEVICE_TABLE(of, sc76930_of_match);

static struct i2c_driver sc76930_charger_driver = {
	.driver = {
		.name = "sc76930-charger",
		.of_match_table = sc76930_of_match,
	},
	.probe = sc76930_charger_probe,
	.remove = sc76930_charger_remove,
	.id_table = sc76930_i2c_id,
};
module_i2c_driver(sc76930_charger_driver);

MODULE_DESCRIPTION("SC76930 18W I2C Switching Charger Driver");
MODULE_LICENSE("GPL v2");
