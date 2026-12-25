/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Copyright (C) 2015, The Linux Foundation. All rights reserved.
 * Copyright (C) 2019-2021 NXP
 */
#ifndef _I2C_DRV_H_
#define _I2C_DRV_H_

#include <linux/i2c.h>

/* kept same as dts */
#define NFC_I2C_DRV_STR			"nxp,pn557"
#define NFC_I2C_DEV_ID			"sn-i2c"

/* Interface specific parameters */
struct i2c_dev {
	struct i2c_client *client;
	/* IRQ parameters */
	bool irq_enabled;
	spinlock_t irq_enabled_lock;
	/* NFC_IRQ wake-up state */
	bool irq_wake_up;
};

int nfc_i2c_dev_probe(struct i2c_client *client);
void nfc_i2c_dev_remove(struct i2c_client *client);
int nfc_i2c_dev_suspend(struct device *device);
int nfc_i2c_dev_resume(struct device *device);

#endif /* _I2C_DRV_H_ */
