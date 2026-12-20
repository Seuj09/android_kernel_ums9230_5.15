/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef CTS_PLAT_QCOM_CONFIG_H
#define CTS_PLAT_QCOM_CONFIG_H

/*
 * Linux 5.15 GKI power management:
 * Do NOT enable 5.4/QCOM drm_panel_notifier (missing in mainline/GKI 5.15).
 * Use standard CONFIG_PM_SLEEP (SIMPLE_DEV_PM_OPS) + optional FB notifier
 * only when CONFIG_FB is enabled.
 */
#ifdef CONFIG_FB
#define CONFIG_CTS_PM_FB_NOTIFIER
#endif

#ifdef CONFIG_PM_SLEEP
#define CONFIG_CTS_PM_GENERIC
#endif

#define CFG_CTS_MAX_I2C_XFER_SIZE           (48u)
#define CFG_CTS_MAX_I2C_READ_SIZE           (2048u)
#define CFG_CTS_MAX_SPI_XFER_SIZE           (8192u)

#define CTS_FW_LOG_REDIRECT_SIGN            0x60
#define CTS_FW_LOG_BUF_LEN                  128

/**
 * #define CFG_CTS_SWAP_XY
 * #define CFG_CTS_WRAP_X
 * #define CFG_CTS_WRAP_Y
 */

#define CFG_CTS_DEVICE_NAME                 "chipone_tddi"
#define CFG_CTS_DRIVER_NAME                 "chipone_tddi"

#if CFG_CTS_MAX_I2C_XFER_SIZE < 8
#error "I2C transfer size should large than 8"
#endif

#ifdef CONFIG_OF
#define CONFIG_CTS_OF
#endif
#ifdef CONFIG_CTS_OF
#define CFG_CTS_OF_DEVICE_ID_NAME           "chipone_tddi"

#define CFG_CTS_OF_INT_GPIO_NAME            "chipone,irq-gpio"
#define CFG_CTS_OF_RST_GPIO_NAME            "chipone,rst-gpio"

#ifdef CFG_CTS_MANUAL_CS
#define CFG_CTS_OF_CS_GPIO_NAME             "chipone,cs-gpio"
#endif

#define CFG_CTS_OF_X_RESOLUTION_NAME        "chipone,x-res"
#define CFG_CTS_OF_Y_RESOLUTION_NAME        "chipone,y-res"

#ifdef CFG_CTS_FW_UPDATE_SYS
#define CFG_CTS_OF_PANEL_SUPPLIER           "chipone,panel-supplier"
#endif
#endif /* CONFIG_CTS_OF */

#endif /* CTS_PLAT_QCOM_CONFIG_H */
