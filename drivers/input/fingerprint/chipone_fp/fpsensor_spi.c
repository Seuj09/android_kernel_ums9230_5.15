// SPDX-License-Identifier: GPL-2.0-only
/*
 * Copyright (C) 2012-2022 fpsensor Technology (Beijing) Co., Ltd.
 * Ported to Linux 5.15 GKI ARM64 for FreeYond M5A (UMS9230).
 */

#include <linux/clk.h>
#include <linux/compat.h>
#include <linux/delay.h>
#include <linux/device.h>
#include <linux/errno.h>
#include <linux/fs.h>
#include <linux/gpio.h>
#include <linux/input.h>
#include <linux/interrupt.h>
#include <linux/irq.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/notifier.h>
#include <linux/of.h>
#include <linux/of_gpio.h>
#include <linux/of_irq.h>
#include <linux/of_platform.h>
#include <linux/platform_device.h>
#include <linux/pm_wakeup.h>
#include <linux/poll.h>
#include <linux/regulator/consumer.h>
#include <linux/slab.h>
#include <linux/uaccess.h>
#if !defined(CONFIG_FB) && defined(CONFIG_PULSECORE)
#include <linux/pulsecore.h>
#endif

#include "fpsensor_spi.h"

#define FPSENSOR_SPI_VERSION              "fpsensor_spi_tee_spreadtrum_v1.22.2-5.15"
#define FPSENSOR_INPUT                    0
#define REMOVE_FPSENSOR_DEV               1
#define SLEEP_WAKEUP_HIGH_LEV             0

#ifdef CONFIG_FB
#define FP_NOTIFY_ON    FB_BLANK_UNBLANK
#define FP_NOTIFY_OFF   FB_BLANK_POWERDOWN
#endif

/* debug log setting */
#define MODNAME "[fpCoreDriver][SN=%u]"
#undef pr_fmt
#define pr_fmt(fmt)  "%s:%d:" fmt, __func__, __LINE__

#define FP_LOG_DEBUG_LEVEL   3
#define FP_LOG_INFO_LEVEL    2
#define FP_LOG_ERROR_LEVEL   1

#define FP_LOG_LEVEL         2

#if (FP_LOG_LEVEL >= FP_LOG_DEBUG_LEVEL)
#define fpsensor_debug(fmt, args...)     pr_debug(MODNAME "[DBG] " fmt, g_cmd_sn, ##args)
#else
#define fpsensor_debug(fmt, args...)     do { } while (0)
#endif
#if (FP_LOG_LEVEL >= FP_LOG_INFO_LEVEL)
#define fpsensor_info(fmt, args...)      pr_info(MODNAME "[INFO] " fmt, g_cmd_sn, ##args)
#else
#define fpsensor_info(fmt, args...)      do { } while (0)
#endif
#if (FP_LOG_LEVEL >= FP_LOG_ERROR_LEVEL)
#define fpsensor_error(fmt, args...)     pr_err(MODNAME "[ERR] " fmt, g_cmd_sn, ##args)
#else
#define fpsensor_error(fmt, args...)     do { } while (0)
#endif

/* platform device name */
#define FPSENSOR_DEV_NAME       "fpsensor"
/* device name after register in character */
#define FPSENSOR_CLASS_NAME     "fpsensor"
#define FPSENSOR_DEV_MAJOR      0
#define FPSENSOR_NR_DEVS        1
#define FPSENSOR_INPUT_NAME     "fpsensor_keys"

#if FPSENSOR_INPUT
#ifndef FPSENSOR_INPUT_HOME_KEY
#define FPSENSOR_INPUT_HOME_KEY     KEY_HOMEPAGE
#define FPSENSOR_INPUT_MENU_KEY     KEY_MENU
#define FPSENSOR_INPUT_BACK_KEY     KEY_BACK
#define FPSENSOR_INPUT_FF_KEY       KEY_POWER
#define FPSENSOR_INPUT_CAMERA_KEY   KEY_CAMERA
#define FPSENSOR_INPUT_OTHER_KEY    KEY_VOLUMEDOWN
#endif

#define FPSENSOR_NAV_UP_KEY     19
#define FPSENSOR_NAV_DOWN_KEY   20
#define FPSENSOR_NAV_LEFT_KEY   21
#define FPSENSOR_NAV_RIGHT_KEY  22
#define FPSENSOR_NAV_TAP_KEY    23
#endif

/* global variables */
static fpsensor_data_t *g_fpsensor;
static uint32_t g_cmd_sn;
static chipone_chip_info fpsensor_chip_info = { 0, 0, "unknown" };

/* -------------------------------------------------------------------- */
/* fingerprint chip hardware configuration                              */
/* -------------------------------------------------------------------- */
static void fpsensor_gpio_free(fpsensor_data_t *fpsensor)
{
	struct device *dev = &fpsensor->platform_device->dev;

	if (gpio_is_valid(fpsensor->irq_gpio)) {
		devm_gpio_free(dev, fpsensor->irq_gpio);
		fpsensor->irq_gpio = -EINVAL;
	}
	if (gpio_is_valid(fpsensor->reset_gpio)) {
		devm_gpio_free(dev, fpsensor->reset_gpio);
		fpsensor->reset_gpio = -EINVAL;
	}
}

static void fpsensor_irq_free(fpsensor_data_t *fpsensor_dev)
{
	if (fpsensor_dev->irq > 0) {
		disable_irq_wake(fpsensor_dev->irq);
		free_irq(fpsensor_dev->irq, fpsensor_dev);
		fpsensor_dev->irq = 0;
		fpsensor_dev->irq_enabled = 0;
	}
}

static int fpsensor_irq_gpio_cfg(fpsensor_data_t *fpsensor)
{
	int error;

	error = gpio_direction_input(fpsensor->irq_gpio);
	if (error)
		fpsensor_info("gpio_direction_input(%d) returned %d (continuing to gpio_to_irq)\n",
			      fpsensor->irq_gpio, error);

	fpsensor->irq = gpio_to_irq(fpsensor->irq_gpio);
	fpsensor_debug("fpsensor irq number[%d]\n", fpsensor->irq);
	if (fpsensor->irq <= 0) {
		fpsensor_error("fpsensor irq gpio to irq failed (%d)!\n", fpsensor->irq);
		fpsensor->irq = 0;
		return -EINVAL;
	}

	return 0;
}

static int fpsensor_request_named_gpio(fpsensor_data_t *fpsensor_dev,
				       const char *primary, const char *fallback,
				       int *gpio)
{
	struct device *dev = &fpsensor_dev->platform_device->dev;
	struct device_node *np = dev->of_node;
	const char *label = primary;
	int ret;

	if (!np)
		return -ENODEV;

	ret = of_get_named_gpio(np, primary, 0);
	if (!gpio_is_valid(ret) && fallback) {
		label = fallback;
		ret = of_get_named_gpio(np, fallback, 0);
	}
	if (!gpio_is_valid(ret)) {
		fpsensor_error("failed to get '%s' / '%s' (%d)\n",
			       primary, fallback ? fallback : "", ret);
		return ret < 0 ? ret : -EINVAL;
	}

	*gpio = ret;
	ret = devm_gpio_request(dev, *gpio, label);
	if (ret) {
		fpsensor_error("failed to request gpio %d (%s): %d\n", *gpio, label, ret);
		*gpio = -EINVAL;
		return ret;
	}

	fpsensor_info("%s gpio=%d\n", label, *gpio);
	return 0;
}

/* delay us after reset */
static void fpsensor_hw_reset(int delay)
{
	if (!g_fpsensor || !gpio_is_valid(g_fpsensor->reset_gpio))
		return;

	fpsensor_debug("entry\n");
	gpio_set_value(g_fpsensor->reset_gpio, 1);
	udelay(100);
	gpio_set_value(g_fpsensor->reset_gpio, 0);
	udelay(1000);
	gpio_set_value(g_fpsensor->reset_gpio, 1);

	if (delay)
		udelay(delay);
	fpsensor_debug("exit\n");
}

static int fpsensor_get_gpio_dts_info(fpsensor_data_t *fpsensor)
{
	int ret;

	fpsensor_debug("entry\n");
	/* FreeYond M5A uses "fpint-gpios"; fallback to "fpsensor,eint-gpio" */
	ret = fpsensor_request_named_gpio(fpsensor, "fpint-gpios",
					  "fpsensor,eint-gpio",
					  &fpsensor->irq_gpio);
	if (ret) {
		fpsensor_error("Failed to request irq GPIO. ret = %d\n", ret);
		return ret;
	}

	/* FreeYond M5A uses "fpreset-gpios"; fallback to "fpsensor,reset-gpio" */
	ret = fpsensor_request_named_gpio(fpsensor, "fpreset-gpios",
					  "fpsensor,reset-gpio",
					  &fpsensor->reset_gpio);
	if (ret) {
		fpsensor_error("Failed to request reset GPIO. ret = %d\n", ret);
		fpsensor_gpio_free(fpsensor);
		return ret;
	}

	gpio_direction_output(fpsensor->reset_gpio, 1);
	fpsensor_hw_reset(4000);

	return 0;
}

static void setRcvIRQ(int val)
{
	if (g_fpsensor)
		g_fpsensor->RcvIRQ = val;
}

static void fpsensor_enable_irq(fpsensor_data_t *fpsensor_dev)
{
	fpsensor_debug("entry\n");
	setRcvIRQ(0);
	if (fpsensor_dev->irq > 0 && fpsensor_dev->irq_enabled == 0) {
		enable_irq(fpsensor_dev->irq);
		fpsensor_dev->irq_enabled = 1;
		fpsensor_debug("fpsensor_enable_irq\n");
	}
	fpsensor_debug("exit\n");
}

static void fpsensor_disable_irq(fpsensor_data_t *fpsensor_dev)
{
	fpsensor_debug("entry\n");

	if (fpsensor_dev->device_available == 0) {
		fpsensor_debug("devices not available\n");
	} else if (fpsensor_dev->irq_enabled == 0) {
		fpsensor_debug("irq already disabled\n");
	} else if (fpsensor_dev->irq > 0) {
		disable_irq_nosync(fpsensor_dev->irq);
		fpsensor_dev->irq_enabled = 0;
		fpsensor_debug("disable interrupt!\n");
	}
	setRcvIRQ(0);
	fpsensor_debug("exit\n");
}

static irqreturn_t fpsensor_irq(int irq, void *handle)
{
	fpsensor_data_t *fpsensor_dev = (fpsensor_data_t *)handle;

#if SLEEP_WAKEUP_HIGH_LEV
	if (fpsensor_dev->suspend_flag == 1) {
		irq_set_irq_type(fpsensor_dev->irq,
				 IRQF_TRIGGER_RISING | IRQF_ONESHOT | IRQF_NO_SUSPEND);
		fpsensor_dev->suspend_flag = 0;
	}
#endif

	smp_rmb();
	if (fpsensor_dev->ttw_wl)
		__pm_wakeup_event(fpsensor_dev->ttw_wl, 1000);
	setRcvIRQ(1);
	wake_up_interruptible(&fpsensor_dev->wq_irq_return);

	return IRQ_HANDLED;
}

/* release and cleanup fpsensor char device */
static void fpsensor_dev_cleanup(fpsensor_data_t *fpsensor)
{
	fpsensor_debug("entry\n");
	if (!fpsensor->dev_registered)
		return;

#if FPSENSOR_INPUT
	if (fpsensor->input != NULL) {
		input_unregister_device(fpsensor->input);
		fpsensor->input = NULL;
	}
#endif
	device_destroy(fpsensor->class, fpsensor->devno);
	class_destroy(fpsensor->class);
	fpsensor->class = NULL;
	cdev_del(&fpsensor->cdev);
	unregister_chrdev_region(fpsensor->devno, FPSENSOR_NR_DEVS);
	fpsensor->dev_registered = false;
	fpsensor_debug("exit\n");
}

#if FPSENSOR_INPUT
static int fpsensor_input_init(fpsensor_data_t *fpsensor_dev)
{
	int status = 0;

	fpsensor_info("entry\n");
	if (!fpsensor_dev)
		return -EINVAL;

	fpsensor_dev->input = input_allocate_device();
	if (!fpsensor_dev->input) {
		fpsensor_error("Failed to allocate input device.\n");
		return -ENOMEM;
	}
	__set_bit(EV_KEY, fpsensor_dev->input->evbit);
	__set_bit(FPSENSOR_INPUT_HOME_KEY, fpsensor_dev->input->keybit);
	__set_bit(FPSENSOR_INPUT_MENU_KEY, fpsensor_dev->input->keybit);
	__set_bit(FPSENSOR_INPUT_BACK_KEY, fpsensor_dev->input->keybit);
	__set_bit(FPSENSOR_INPUT_FF_KEY, fpsensor_dev->input->keybit);
	__set_bit(FPSENSOR_NAV_TAP_KEY, fpsensor_dev->input->keybit);
	__set_bit(FPSENSOR_NAV_UP_KEY, fpsensor_dev->input->keybit);
	__set_bit(FPSENSOR_NAV_DOWN_KEY, fpsensor_dev->input->keybit);
	__set_bit(FPSENSOR_NAV_RIGHT_KEY, fpsensor_dev->input->keybit);
	__set_bit(FPSENSOR_NAV_LEFT_KEY, fpsensor_dev->input->keybit);
	__set_bit(FPSENSOR_INPUT_CAMERA_KEY, fpsensor_dev->input->keybit);
	fpsensor_dev->input->name = FPSENSOR_INPUT_NAME;
	if (input_register_device(fpsensor_dev->input)) {
		fpsensor_error("Failed to register input device.\n");
		input_free_device(fpsensor_dev->input);
		fpsensor_dev->input = NULL;
		status = -ENODEV;
	}

	return status;
}
#endif

static int fpsensor_enable_power(fpsensor_data_t *fpsensor_dev)
{
	struct device *dev = &fpsensor_dev->platform_device->dev;
	struct device_node *power_node = dev->of_node;
	int ret = 0;

	if (!power_node)
		return 0;

	fpsensor_dev->ctrl_power = of_property_read_bool(power_node, "fpsensor-ctrl-power");
	if (!fpsensor_dev->ctrl_power)
		return 0;

	fpsensor_dev->pwr_by_gpio = of_property_read_bool(power_node, "fpsensor-gpio-vcc-enable");
	if (fpsensor_dev->pwr_by_gpio) {
		fpsensor_dev->vcc_33v_pin = of_get_named_gpio(power_node, "fpsensor,gpio_vcc_en", 0);
		if (!gpio_is_valid(fpsensor_dev->vcc_33v_pin)) {
			fpsensor_error("vcc_33v_pin gpio is invalid\n");
			return -ENODEV;
		}
		ret = gpio_request(fpsensor_dev->vcc_33v_pin, "fpsensor_dev-33v-gpio");
		if (ret < 0) {
			fpsensor_error("vcc_33v_pin request failed (%d)\n", ret);
			fpsensor_dev->vcc_33v_pin = -EINVAL;
			return ret;
		}
		gpio_direction_output(fpsensor_dev->vcc_33v_pin, 1);
	} else {
		fpsensor_dev->vdd_reg = regulator_get(dev, "vcc_fp");
		if (IS_ERR(fpsensor_dev->vdd_reg)) {
			ret = PTR_ERR(fpsensor_dev->vdd_reg);
			fpsensor_dev->vdd_reg = NULL;
			fpsensor_error("get regulator failed (%d)\n", ret);
			return ret;
		}
		ret = regulator_set_voltage(fpsensor_dev->vdd_reg, 2800000, 2800000);
		if (ret) {
			fpsensor_error("regulator_set_voltage failed (%d)\n", ret);
			goto err_put_reg;
		}
		ret = regulator_enable(fpsensor_dev->vdd_reg);
		if (ret) {
			fpsensor_error("regulator enable failed (%d)\n", ret);
			goto err_put_reg;
		}
	}

	return 0;

err_put_reg:
	regulator_put(fpsensor_dev->vdd_reg);
	fpsensor_dev->vdd_reg = NULL;
	return ret;
}

static int fpsensor_disable_power(fpsensor_data_t *fpsensor_dev)
{
	int ret = 0;

	if (!fpsensor_dev->ctrl_power)
		return 0;

	if (fpsensor_dev->pwr_by_gpio) {
		if (gpio_is_valid(fpsensor_dev->vcc_33v_pin)) {
			gpio_set_value(fpsensor_dev->vcc_33v_pin, 0);
			gpio_free(fpsensor_dev->vcc_33v_pin);
			fpsensor_dev->vcc_33v_pin = -EINVAL;
		}
	} else if (!IS_ERR_OR_NULL(fpsensor_dev->vdd_reg)) {
		ret = regulator_disable(fpsensor_dev->vdd_reg);
		if (ret)
			fpsensor_error("regulator disable failed (%d)\n", ret);
		regulator_put(fpsensor_dev->vdd_reg);
		fpsensor_dev->vdd_reg = NULL;
	}

	return ret;
}

static long fpsensor_ioctl(struct file *filp, unsigned int cmd, unsigned long arg)
{
	fpsensor_data_t *fpsensor_dev = (fpsensor_data_t *)filp->private_data;
	int retval = 0;
	unsigned int val = 0;
	int irqf;
#if FPSENSOR_INPUT
	struct fpsensor_key fpsensor_key;
	uint32_t key_event;
#endif

	if (!fpsensor_dev)
		return -ENODEV;

	fpsensor_debug("fpsensor ioctl cmd: 0x%x\n", cmd);
	fpsensor_dev->cancel = 0;

	switch (cmd) {
	case FPSENSOR_IOC_INIT:
		fpsensor_info("fpsensor init started\n");
		if (fpsensor_dev->irq > 0) {
			fpsensor_info("fpsensor already initialized\n");
			break;
		}
		retval = fpsensor_get_gpio_dts_info(fpsensor_dev);
		if (retval)
			break;

		retval = fpsensor_irq_gpio_cfg(fpsensor_dev);
		if (retval) {
			fpsensor_gpio_free(fpsensor_dev);
			break;
		}

		irqf = IRQF_TRIGGER_RISING | IRQF_ONESHOT | IRQF_NO_SUSPEND;
		retval = request_threaded_irq(fpsensor_dev->irq, fpsensor_irq, NULL,
					      irqf,
					      dev_name(&fpsensor_dev->platform_device->dev),
					      fpsensor_dev);
		if (retval != 0) {
			fpsensor_error("irq request failed, retval = %d\n", retval);
			fpsensor_dev->irq = 0;
			fpsensor_gpio_free(fpsensor_dev);
			break;
		}

		enable_irq_wake(fpsensor_dev->irq);
		fpsensor_dev->device_available = 1;
		fpsensor_dev->irq_enabled = 1;
		fpsensor_disable_irq(fpsensor_dev);
		fpsensor_enable_power(fpsensor_dev);
		fpsensor_info("fpsensor init finished\n");
		break;

	case FPSENSOR_IOC_EXIT:
		fpsensor_disable_irq(fpsensor_dev);
		fpsensor_dev->device_available = 0;
		fpsensor_irq_free(fpsensor_dev);
		fpsensor_gpio_free(fpsensor_dev);
		fpsensor_info("fpsensor exit finished\n");
		break;

	case FPSENSOR_IOC_RESET:
		fpsensor_debug("chip reset command\n");
		fpsensor_hw_reset(4000);
		break;

	case FPSENSOR_IOC_ENABLE_IRQ:
		fpsensor_debug("chip enable IRQ command\n");
		fpsensor_enable_irq(fpsensor_dev);
		break;

	case FPSENSOR_IOC_DISABLE_IRQ:
		fpsensor_debug("chip disable IRQ command\n");
		fpsensor_disable_irq(fpsensor_dev);
		break;

	case FPSENSOR_IOC_GET_INT_VAL:
		if (gpio_is_valid(fpsensor_dev->irq_gpio))
			val = gpio_get_value(fpsensor_dev->irq_gpio);
		if (copy_to_user((void __user *)arg, &val, sizeof(uint32_t))) {
			fpsensor_error("Failed to copy data to user\n");
			retval = -EFAULT;
			break;
		}
		retval = 0;
		break;

	case FPSENSOR_IOC_ENABLE_SPI_CLK:
		fpsensor_debug("ENABLE_SPI_CLK\n");
		break;

	case FPSENSOR_IOC_DISABLE_SPI_CLK:
		fpsensor_debug("DISABLE_SPI_CLK\n");
		break;

	case FPSENSOR_IOC_ENABLE_POWER:
		fpsensor_debug("FPSENSOR_IOC_ENABLE_POWER\n");
		break;

	case FPSENSOR_IOC_DISABLE_POWER:
		fpsensor_debug("FPSENSOR_IOC_DISABLE_POWER\n");
		fpsensor_disable_power(fpsensor_dev);
		break;

	case FPSENSOR_IOC_INIT_INPUT_DEV:
		fpsensor_debug("FPSENSOR_IOC_INIT_INPUT_DEV\n");
#if FPSENSOR_INPUT
		retval = fpsensor_input_init(fpsensor_dev);
		if (retval)
			fpsensor_error("fpsensor input init fail\n");
#endif
		break;

#if FPSENSOR_INPUT
	case FPSENSOR_IOC_INPUT_KEY_EVENT:
		if (copy_from_user(&fpsensor_key, (void __user *)arg, sizeof(struct fpsensor_key))) {
			fpsensor_error("Failed to copy input key event from user\n");
			retval = -EFAULT;
			break;
		}
		if (fpsensor_key.key == FPSENSOR_KEY_HOME)
			key_event = FPSENSOR_INPUT_HOME_KEY;
		else if (fpsensor_key.key == FPSENSOR_KEY_POWER)
			key_event = FPSENSOR_INPUT_FF_KEY;
		else if (fpsensor_key.key == FPSENSOR_KEY_CAPTURE)
			key_event = FPSENSOR_INPUT_CAMERA_KEY;
		else
			key_event = FPSENSOR_INPUT_OTHER_KEY;

		if (fpsensor_dev->input) {
			if ((fpsensor_key.key == FPSENSOR_KEY_POWER ||
			     fpsensor_key.key == FPSENSOR_KEY_CAPTURE) &&
			    fpsensor_key.value == 1) {
				input_report_key(fpsensor_dev->input, key_event, 1);
				input_sync(fpsensor_dev->input);
				input_report_key(fpsensor_dev->input, key_event, 0);
				input_sync(fpsensor_dev->input);
			} else if (fpsensor_key.key == FPSENSOR_KEY_UP) {
				input_report_key(fpsensor_dev->input, FPSENSOR_NAV_UP_KEY, 1);
				input_sync(fpsensor_dev->input);
				input_report_key(fpsensor_dev->input, FPSENSOR_NAV_UP_KEY, 0);
				input_sync(fpsensor_dev->input);
			} else if (fpsensor_key.key == FPSENSOR_KEY_DOWN) {
				input_report_key(fpsensor_dev->input, FPSENSOR_NAV_DOWN_KEY, 1);
				input_sync(fpsensor_dev->input);
				input_report_key(fpsensor_dev->input, FPSENSOR_NAV_DOWN_KEY, 0);
				input_sync(fpsensor_dev->input);
			} else if (fpsensor_key.key == FPSENSOR_KEY_RIGHT) {
				input_report_key(fpsensor_dev->input, FPSENSOR_NAV_RIGHT_KEY, 1);
				input_sync(fpsensor_dev->input);
				input_report_key(fpsensor_dev->input, FPSENSOR_NAV_RIGHT_KEY, 0);
				input_sync(fpsensor_dev->input);
			} else if (fpsensor_key.key == FPSENSOR_KEY_LEFT) {
				input_report_key(fpsensor_dev->input, FPSENSOR_NAV_LEFT_KEY, 1);
				input_sync(fpsensor_dev->input);
				input_report_key(fpsensor_dev->input, FPSENSOR_NAV_LEFT_KEY, 0);
				input_sync(fpsensor_dev->input);
			} else if (fpsensor_key.key == FPSENSOR_KEY_TAP) {
				input_report_key(fpsensor_dev->input, FPSENSOR_NAV_TAP_KEY, 1);
				input_sync(fpsensor_dev->input);
				input_report_key(fpsensor_dev->input, FPSENSOR_NAV_TAP_KEY, 0);
				input_sync(fpsensor_dev->input);
			} else if (fpsensor_key.key != FPSENSOR_KEY_POWER &&
				   fpsensor_key.key != FPSENSOR_KEY_CAPTURE) {
				input_report_key(fpsensor_dev->input, key_event, fpsensor_key.value);
				input_sync(fpsensor_dev->input);
			}
		}
		break;
#endif

	case FPSENSOR_IOC_ENTER_SLEEP_MODE:
		fpsensor_debug("FPSENSOR_IOC_ENTER_SLEEP_MODE\n");
		break;

	case FPSENSOR_IOC_REMOVE:
		fpsensor_disable_irq(fpsensor_dev);
		fpsensor_dev->device_available = 0;
		fpsensor_irq_free(fpsensor_dev);
		fpsensor_gpio_free(fpsensor_dev);
#if REMOVE_FPSENSOR_DEV
		fpsensor_dev_cleanup(fpsensor_dev);
#endif
#ifdef CONFIG_FB
		if (fpsensor_dev->fb_registered) {
			fb_unregister_client(&fpsensor_dev->notifier);
			fpsensor_dev->fb_registered = false;
		}
#elif defined(CONFIG_PULSECORE)
		if (fpsensor_dev->fb_registered) {
			pulsecore_unregister_screen_notifier(&fpsensor_dev->notifier);
			fpsensor_dev->fb_registered = false;
		}
#endif
		if (fpsensor_dev->ttw_wl) {
			wakeup_source_unregister(fpsensor_dev->ttw_wl);
			fpsensor_dev->ttw_wl = NULL;
		}
		fpsensor_disable_power(fpsensor_dev);
		fpsensor_info("remove finished\n");
		break;

	case FPSENSOR_IOC_CANCEL_WAIT:
		fpsensor_debug("FPSENSOR CANCEL WAIT\n");
		fpsensor_dev->cancel = 1;
		wake_up_interruptible(&fpsensor_dev->wq_irq_return);
		break;

	case FPSENSOR_IOC_GET_FP_STATUS:
		val = fpsensor_dev->fb_status;
		fpsensor_debug("FPSENSOR_IOC_GET_FP_STATUS %u\n", val);
		if (copy_to_user((void __user *)arg, &val, sizeof(uint32_t))) {
			fpsensor_error("Failed to copy data to user\n");
			retval = -EFAULT;
			break;
		}
		retval = 0;
		break;

	case FPSENSOR_IOC_ENABLE_REPORT_BLANKON:
		if (copy_from_user(&val, (void __user *)arg, sizeof(uint32_t))) {
			retval = -EFAULT;
			break;
		}
		fpsensor_dev->enable_report_blankon = val;
		fpsensor_info("FPSENSOR_IOC_ENABLE_REPORT_BLANKON: %u\n", val);
		break;

	case FPSENSOR_IOC_UPDATE_DRIVER_SN:
		if (copy_from_user(&g_cmd_sn, (void __user *)arg, sizeof(uint32_t))) {
			fpsensor_error("Failed to copy g_cmd_sn from user\n");
			retval = -EFAULT;
			break;
		}
		break;

	case FPSENSOR_IOC_GET_CHIP_INFO:
		if (copy_from_user(&fpsensor_chip_info, (void __user *)arg,
				   sizeof(fpsensor_chip_info))) {
			fpsensor_error("Failed to get fpsensor_chip_info from user\n");
			retval = -EFAULT;
			break;
		}
		fpsensor_chip_info.ver_name[sizeof(fpsensor_chip_info.ver_name) - 1] = '\0';
		fpsensor_info("chip info: hardware_id=0x%x sensor_id=%d version=%s\n",
			      fpsensor_chip_info.hardware_id,
			      fpsensor_chip_info.sensor_id,
			      fpsensor_chip_info.ver_name);
		break;

	default:
		fpsensor_error("fpsensor doesn't support this command(0x%x)\n", cmd);
		break;
	}

	return retval;
}

#ifdef CONFIG_COMPAT
static long fpsensor_compat_ioctl(struct file *filp, unsigned int cmd, unsigned long arg)
{
	return fpsensor_ioctl(filp, cmd, (unsigned long)compat_ptr(arg));
}
#endif

static __poll_t fpsensor_poll(struct file *filp, struct poll_table_struct *wait)
{
	fpsensor_data_t *fpsensor_dev = (fpsensor_data_t *)filp->private_data;
	__poll_t ret = 0;

	if (!fpsensor_dev)
		return EPOLLERR;

	poll_wait(filp, &fpsensor_dev->wq_irq_return, wait);
	if (fpsensor_dev->cancel == 1) {
		fpsensor_dev->cancel = 0;
		return EPOLLERR;
	}

	if (fpsensor_dev->RcvIRQ) {
		ret |= EPOLLIN;
		if (fpsensor_dev->RcvIRQ == 2)
			ret |= EPOLLHUP;
		else
			ret |= EPOLLRDNORM;
	}

	return ret;
}

static int fpsensor_open(struct inode *inode, struct file *filp)
{
	fpsensor_data_t *fpsensor_dev;

	fpsensor_debug("entry\n");
	fpsensor_dev = container_of(inode->i_cdev, fpsensor_data_t, cdev);
	fpsensor_dev->users++;
	fpsensor_dev->device_available = 1;
	filp->private_data = fpsensor_dev;
	fpsensor_debug("exit\n");
	return 0;
}

static int fpsensor_release(struct inode *inode, struct file *filp)
{
	fpsensor_data_t *fpsensor_dev = filp->private_data;

	fpsensor_debug("entry\n");
	filp->private_data = NULL;
	if (!fpsensor_dev)
		return 0;

	if (fpsensor_dev->users > 0)
		fpsensor_dev->users--;
	if (fpsensor_dev->users == 0) {
		fpsensor_debug("disable_irq. irq = %d\n", fpsensor_dev->irq);
		fpsensor_disable_irq(fpsensor_dev);
		fpsensor_dev->device_available = 0;
	}
	fpsensor_debug("exit\n");
	return 0;
}

static ssize_t fpsensor_read(struct file *filp, char __user *buf,
			     size_t count, loff_t *f_pos)
{
	fpsensor_error("Not support read operation in TEE version\n");
	return -EFAULT;
}

static ssize_t fpsensor_write(struct file *filp, const char __user *buf,
			      size_t count, loff_t *f_pos)
{
	fpsensor_error("Not support write operation in TEE version\n");
	return -EFAULT;
}

static const struct file_operations fpsensor_fops = {
	.owner          = THIS_MODULE,
	.write          = fpsensor_write,
	.read           = fpsensor_read,
	.unlocked_ioctl = fpsensor_ioctl,
#ifdef CONFIG_COMPAT
	.compat_ioctl   = fpsensor_compat_ioctl,
#endif
	.open           = fpsensor_open,
	.release        = fpsensor_release,
	.poll           = fpsensor_poll,
};

/* create and register a char device for fpsensor */
static int fpsensor_dev_setup(fpsensor_data_t *fpsensor)
{
	int ret = 0;
	dev_t dev_no = 0;
	struct device *dev = NULL;
	int fpsensor_dev_major = FPSENSOR_DEV_MAJOR;
	int fpsensor_dev_minor = 0;

	fpsensor_debug("entry\n");

	if (fpsensor_dev_major > 0) {
		dev_no = MKDEV(fpsensor_dev_major, fpsensor_dev_minor);
		ret = register_chrdev_region(dev_no, FPSENSOR_NR_DEVS, FPSENSOR_DEV_NAME);
	} else {
		ret = alloc_chrdev_region(&dev_no, fpsensor_dev_minor,
					  FPSENSOR_NR_DEVS, FPSENSOR_DEV_NAME);
		fpsensor_dev_major = MAJOR(dev_no);
		fpsensor_dev_minor = MINOR(dev_no);
		fpsensor_info("fpsensor device major=%d minor=%d\n",
			      fpsensor_dev_major, fpsensor_dev_minor);
	}

	if (ret < 0) {
		fpsensor_error("can not get device major number %d\n", fpsensor_dev_major);
		return ret;
	}

	cdev_init(&fpsensor->cdev, &fpsensor_fops);
	fpsensor->cdev.owner = THIS_MODULE;
	fpsensor->devno = dev_no;
	ret = cdev_add(&fpsensor->cdev, dev_no, FPSENSOR_NR_DEVS);
	if (ret) {
		fpsensor_error("add char dev for fpsensor failed\n");
		goto release_region;
	}

	fpsensor->class = class_create(THIS_MODULE, FPSENSOR_CLASS_NAME);
	if (IS_ERR(fpsensor->class)) {
		fpsensor_error("create fpsensor class failed\n");
		ret = PTR_ERR(fpsensor->class);
		fpsensor->class = NULL;
		goto release_cdev;
	}

	dev = device_create(fpsensor->class, &fpsensor->platform_device->dev,
			    dev_no, fpsensor, FPSENSOR_DEV_NAME);
	if (IS_ERR(dev)) {
		fpsensor_error("create device for fpsensor failed\n");
		ret = PTR_ERR(dev);
		goto release_class;
	}

	fpsensor->device = dev;
	fpsensor->dev_registered = true;
	return 0;

release_class:
	class_destroy(fpsensor->class);
	fpsensor->class = NULL;
release_cdev:
	cdev_del(&fpsensor->cdev);
release_region:
	unregister_chrdev_region(dev_no, FPSENSOR_NR_DEVS);
	return ret;
}

#ifdef CONFIG_FB
static int fpsensor_fb_notifier_callback(struct notifier_block *self,
					 unsigned long event, void *data)
{
	struct fb_event *evdata = data;
	fpsensor_data_t *fpsensor_dev = container_of(self, fpsensor_data_t, notifier);
	int blank;

	if (event != FB_EVENT_BLANK || !evdata || !evdata->data)
		return 0;

	blank = *(int *)evdata->data;
	switch (blank) {
	case FP_NOTIFY_ON:
		fpsensor_dev->fb_status = 1;
		if (fpsensor_dev->enable_report_blankon) {
			fpsensor_dev->RcvIRQ = 2;
			wake_up_interruptible(&fpsensor_dev->wq_irq_return);
		}
		break;
	case FP_NOTIFY_OFF:
		fpsensor_dev->fb_status = 0;
		break;
	default:
		break;
	}

	return 0;
}
#elif defined(CONFIG_PULSECORE)
static int fpsensor_screen_notifier_callback(struct notifier_block *self,
					     unsigned long event, void *data)
{
	fpsensor_data_t *fpsensor_dev = container_of(self, fpsensor_data_t, notifier);

	if (event) {
		fpsensor_dev->fb_status = 1;
		if (fpsensor_dev->enable_report_blankon) {
			fpsensor_dev->RcvIRQ = 2;
			wake_up_interruptible(&fpsensor_dev->wq_irq_return);
		}
	} else {
		fpsensor_dev->fb_status = 0;
	}

	return NOTIFY_OK;
}
#endif

static int fpsensor_probe(struct platform_device *pdev)
{
	int status = 0;
	fpsensor_data_t *fpsensor_dev;

	if (!pdev->dev.of_node)
		return -ENODEV;

	fpsensor_dev = kzalloc(sizeof(*fpsensor_dev), GFP_KERNEL);
	if (!fpsensor_dev)
		return -ENOMEM;

	g_fpsensor = fpsensor_dev;
	platform_set_drvdata(pdev, fpsensor_dev);
	fpsensor_dev->platform_device = pdev;
	fpsensor_dev->irq_gpio = -EINVAL;
	fpsensor_dev->reset_gpio = -EINVAL;
	fpsensor_dev->power_gpio = -EINVAL;
	fpsensor_dev->vcc_33v_pin = -EINVAL;
	fpsensor_dev->fb_status = 1;

	status = fpsensor_dev_setup(fpsensor_dev);
	if (status) {
		fpsensor_error("fpsensor setup char device failed, %d\n", status);
		goto release_drv_data;
	}

	init_waitqueue_head(&fpsensor_dev->wq_irq_return);
	fpsensor_dev->ttw_wl = wakeup_source_register(&pdev->dev, "fpsensor_ttw_wl");
	if (!fpsensor_dev->ttw_wl)
		fpsensor_error("wakeup_source_register failed\n");

	fpsensor_dev->device_available = 1;

#ifdef CONFIG_FB
	fpsensor_dev->notifier.notifier_call = fpsensor_fb_notifier_callback;
	if (fb_register_client(&fpsensor_dev->notifier) == 0)
		fpsensor_dev->fb_registered = true;
#elif defined(CONFIG_PULSECORE)
	fpsensor_dev->notifier.notifier_call = fpsensor_screen_notifier_callback;
	if (pulsecore_register_screen_notifier(&fpsensor_dev->notifier) == 0)
		fpsensor_dev->fb_registered = true;
#endif

	fpsensor_info("finished, driver version: %s\n", FPSENSOR_SPI_VERSION);
	return 0;

release_drv_data:
	platform_set_drvdata(pdev, NULL);
	kfree(fpsensor_dev);
	g_fpsensor = NULL;
	return status;
}

static int fpsensor_remove(struct platform_device *pdev)
{
	fpsensor_data_t *fpsensor_dev = platform_get_drvdata(pdev);

	if (fpsensor_dev) {
		fpsensor_disable_irq(fpsensor_dev);
		fpsensor_dev->device_available = 0;
		fpsensor_irq_free(fpsensor_dev);
		fpsensor_gpio_free(fpsensor_dev);
		fpsensor_dev_cleanup(fpsensor_dev);
#ifdef CONFIG_FB
		if (fpsensor_dev->fb_registered) {
			fb_unregister_client(&fpsensor_dev->notifier);
			fpsensor_dev->fb_registered = false;
		}
#elif defined(CONFIG_PULSECORE)
		if (fpsensor_dev->fb_registered) {
			pulsecore_unregister_screen_notifier(&fpsensor_dev->notifier);
			fpsensor_dev->fb_registered = false;
		}
#endif
		if (fpsensor_dev->ttw_wl) {
			wakeup_source_unregister(fpsensor_dev->ttw_wl);
			fpsensor_dev->ttw_wl = NULL;
		}
		fpsensor_disable_power(fpsensor_dev);
		platform_set_drvdata(pdev, NULL);
		kfree(fpsensor_dev);
	}
	g_fpsensor = NULL;
	return 0;
}

#ifdef CONFIG_PM_SLEEP
static int fpsensor_suspend(struct device *dev)
{
#if SLEEP_WAKEUP_HIGH_LEV
	fpsensor_data_t *fpsensor_dev = dev_get_drvdata(dev);

	if (fpsensor_dev && fpsensor_dev->irq > 0) {
		irq_set_irq_type(fpsensor_dev->irq,
				 IRQF_TRIGGER_HIGH | IRQF_ONESHOT | IRQF_NO_SUSPEND);
		fpsensor_dev->suspend_flag = 1;
	}
#endif
	return 0;
}

static int fpsensor_resume(struct device *dev)
{
	return 0;
}
#endif

static SIMPLE_DEV_PM_OPS(fpsensor_pm_ops, fpsensor_suspend, fpsensor_resume);

static const struct of_device_id fpsensor_of_match[] = {
	{ .compatible = "chipone,fingerprint", },
	{ .compatible = "sprd,fingerprint-fpsensor", },
	{ }
};
MODULE_DEVICE_TABLE(of, fpsensor_of_match);

static struct platform_driver fpsensor_driver = {
	.driver = {
		.name = FPSENSOR_DEV_NAME,
		.owner = THIS_MODULE,
		.of_match_table = fpsensor_of_match,
		.pm = &fpsensor_pm_ops,
	},
	.probe = fpsensor_probe,
	.remove = fpsensor_remove,
};
module_platform_driver(fpsensor_driver);

MODULE_AUTHOR("xhli");
MODULE_DESCRIPTION("Chipone/fpsensor Fingerprint TEE platform driver");
MODULE_LICENSE("GPL");
MODULE_ALIAS("platform:fpsensor-drivers");
