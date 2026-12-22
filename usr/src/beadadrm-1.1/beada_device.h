// SPDX-License-Identifier: GPL-2.0+
/*
 * Copyright 2019 Hans de Goede <hdegoede@redhat.com>
 *
 * Modified by HackJob, 2026-07-14, from JT365/beada branch ub-6.11.0
 * (commit 9e4d98f1e88c): declarations follow the synchronous buffer
 * design in beada_device.c.
 * Modified by HackJob, 2026-12-22 (1.1): failure counter, back-off time
 * and test-build fault state; the unused id field and the prototypes of
 * file-local functions are gone. See README.provenance.
 */

#ifndef _BEADA_DEVICE_H_
#define _BEADA_DEVICE_H_

#include <drm/drm_connector.h>
#include <drm/drm_drv.h>
#include <drm/drm_edid.h>
#include <drm/drm_simple_kms_helper.h>
#include <drm/drm_rect.h>
#include <linux/usb.h>
#include <linux/iosys-map.h>

#include "statusLinkProtocol.h"
#include "panelLinkProtocol.h"

#define MODEL_5		0
#define MODEL_7		1
#define MODEL_6		2
#define MODEL_3		3
#define MODEL_4		4
#define MODEL_5C		10
#define MODEL_5T		11
#define MODEL_7C		12
#define MODEL_3C		13
#define MODEL_4C		14
#define MODEL_6C		15
#define MODEL_6S		16
#define MODEL_2			17
#define MODEL_2W		18
#define MODEL_7S		19
#define MODEL_5S		20
#define MODEL_8			21
#define MODEL_11		22
#define MODEL_9			23
#define MODEL_Y			24
#define MODEL_X			25
#define MODEL_Z			26

/* Largest panel geometry we are willing to accept from the device. */
#define BEADA_MAX_DIM		4096

typedef struct _GEOMETRIC_PARA {
	char *name;
	unsigned int	width;
	unsigned int	height;
	unsigned int	margin;
	unsigned int	format;
	unsigned int	width_mm;
	unsigned int	height_mm;
} GEOMETRIC_PARA;

#ifdef BEADA_TEST
/* Fault-injection state, test builds only (see test_fail in beada_device.c). */
struct beada_test {
	bool		probe1;
	bool		nobackoff;
	bool		tag_armed;
	bool		tag_reported;
	unsigned int	tag_secs;
	unsigned int	short_left;
	unsigned int	forced;
	unsigned long	tag_start;
	unsigned long	tag_until;
	unsigned long	tag_last;
};
#endif

struct beada_device {
	struct drm_device				dev;
	struct backlight_device			*bl_dev;
	struct drm_simple_display_pipe	pipe;
	struct drm_connector			conn;
	struct usb_device				*udev;
	struct device					*dmadev;

	STATUSLINK_INFO	info;
	unsigned int screen;
	unsigned int version;
	GEOMETRIC_PARA geometrics;

	/* Fixed EDID with this panel's geometry, model and serial filled in. */
	struct edid s_edid;

	unsigned char	*cmd_buf;
	unsigned char	*tag_buf;
	unsigned char	*draw_buf;
	size_t			draw_len;
	struct iosys_map	dest_map;
	struct drm_rect old_rect;
	unsigned int	misc_rcv_ept;
	unsigned int	misc_snd_ept;
	unsigned int	data_snd_ept;

	/* consecutive failed updates, and the earliest next try once backing off */
	unsigned int	fail_count;
	unsigned long	next_try;
	/* send one Panel-Link END before the first stream tag after probe */
	bool		end_pending;
#ifdef BEADA_TEST
	struct beada_test	test;
#endif
};

#define to_beada(__dev) container_of(__dev, struct beada_device, dev)

int beada_misc_request(struct beada_device *beada);
int beada_conn_get_modes(struct drm_connector *connector);
void beada_edid_setup(struct beada_device *beada);
int beada_buffers_init(struct beada_device *beada);
void beada_fb_mark_dirty(struct drm_framebuffer *fb, const struct iosys_map *map, struct drm_rect *rect, struct drm_format_conv_state *fmtcnv_state);
void beada_stop_fb_update(struct beada_device *beada);
int beada_set_backlight(struct beada_device *beada, int val);

#endif /* _BEADA_DEVICE_H_ */

