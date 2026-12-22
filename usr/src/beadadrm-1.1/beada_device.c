// SPDX-License-Identifier: GPL-2.0+
/*
 * Copyright 2019 Hans de Goede <hdegoede@redhat.com>
 *
 * Modified by HackJob, 2026-07-14, from JT365/beada branch ub-6.11.0
 * (commit 9e4d98f1e88c): the asynchronous URB transmitter is replaced by
 * synchronous usb_bulk_msg() transfers into DRM-managed buffers.
 * Modified by HackJob, 2026-08-08: a short pixel transfer re-tags and
 * resends the frame.
 * Modified by HackJob, 2026-12-22 (1.1): the probe retries the panel
 * info request, a Panel-Link END precedes the first stream tag after a
 * probe, transfer errors are rate-limited and back off, the EDID
 * names the model and the panel's serial, and file-local symbols are
 * static. See README.provenance.
 */

#include <linux/delay.h>
#include <linux/jiffies.h>
#include <linux/module.h>
#include <linux/usb.h>

#include <drm/drm_atomic_helper.h>
#include <drm/drm_atomic_state_helper.h>
#include <drm/drm_damage_helper.h>
#include <drm/drm_drv.h>
#include <drm/drm_edid.h>
#include <drm/drm_fbdev_shmem.h>
#include <drm/drm_fb_helper.h>
#include <drm/drm_file.h>
#include <drm/drm_format_helper.h>
#include <drm/drm_framebuffer.h>
#include <drm/drm_gem_atomic_helper.h>
#include <drm/drm_gem_framebuffer_helper.h>
#include <drm/drm_gem_shmem_helper.h>
#include <drm/drm_ioctl.h>
#include <drm/drm_managed.h>

#include "statusLinkProtocol.h"
#include "panelLinkProtocol.h"
#include "beada_device.h"

#define RGB565_BPP			16
#define CMD_TIMEOUT			msecs_to_jiffies(200)
#define DATA_TIMEOUT			msecs_to_jiffies(1000)
#define PANELLINK_MAX_DELAY		msecs_to_jiffies(2000)
#define CMD_SIZE			512*4

/* Probe: the panel info request is tried this many times, this far apart. */
#define BEADA_PROBE_TRIES		3
#define BEADA_PROBE_GAP_MS		500

/*
 * Back-off: after this many consecutive failed updates, an update is
 * attempted at most once per BEADA_BACKOFF_INTERVAL; the others are
 * skipped and send nothing.
 */
#define BEADA_BACKOFF_AFTER		5
#define BEADA_BACKOFF_INTERVAL		(10 * HZ)

/*
 * Panel-Link stream format advertised in the PL_TYPE_START tag.
 *
 * These are GStreamer caps, and the media type matters: "video/x-raw" declares
 * a continuous stream, "image/x-raw" a still image. NXElec's own beadapanel
 * daemon always sends "video/x-raw, format=RGB16" -- and RGB16 is what we
 * actually produce (drm_fb_xrgb8888_to_rgb565(..., swab=false)).
 *
 *   0 = video/x-raw, RGB16  (what the vendor daemon sends)
 *   1 = image/x-raw,  BGR16 (what santa_claus[] requests for most models)
 *  -1 = use the per-model value from santa_claus[]
 */
static int panel_format = -1;
module_param(panel_format, int, 0444);
MODULE_PARM_DESC(panel_format,
	"Panel-Link stream format: 0 = video/x-raw RGB16, 1 = image/x-raw BGR16, "
	"-1 = per-model default from santa_claus[] (default: -1)");

#ifdef BEADA_TEST
/*
 * Fault injection for test builds only (BEADA_TEST=1); the DKMS build never
 * compiles this in. Comma-separated: probe1 (the first panel info request
 * fails), tag:<seconds> (every stream tag fails for that long, counted from
 * the first update), short:<n> (the next n pixel transfers report one byte
 * short), nobackoff (failed updates never back off).
 */
static char *test_fail = "";
module_param(test_fail, charp, 0444);
MODULE_PARM_DESC(test_fail,
	"Test builds only: probe1, tag:<seconds>, short:<n>, nobackoff");

static void beada_test_init(struct beada_device *beada)
{
	struct beada_test *t = &beada->test;
	char *opts, *cur, *tok;

	memset(t, 0, sizeof(*t));
	opts = kstrdup(test_fail, GFP_KERNEL);
	if (!opts)
		return;
	cur = opts;
	while ((tok = strsep(&cur, ",")) != NULL) {
		if (!strcmp(tok, "probe1")) {
			t->probe1 = true;
		} else if (!strcmp(tok, "nobackoff")) {
			t->nobackoff = true;
		} else if (!strncmp(tok, "tag:", 4)) {
			if (kstrtouint(tok + 4, 10, &t->tag_secs))
				t->tag_secs = 0;
		} else if (!strncmp(tok, "short:", 6)) {
			if (kstrtouint(tok + 6, 10, &t->short_left))
				t->short_left = 0;
		} else if (*tok) {
			dev_warn(&beada->udev->dev,
				"test_fail: unknown option '%s'\n", tok);
		}
	}
	kfree(opts);
	dev_info(&beada->udev->dev,
		"test_fail: probe1=%d tag=%us short=%u nobackoff=%d\n",
		t->probe1, t->tag_secs, t->short_left, t->nobackoff);
}

static bool beada_test_probe_fail(struct beada_device *beada, int attempt)
{
	if (!beada->test.probe1 || attempt != 1)
		return false;
	dev_info(&beada->udev->dev, "test_fail: probe attempt 1 failed\n");
	return true;
}

static bool beada_test_tag_fail(struct beada_device *beada)
{
	struct beada_test *t = &beada->test;
	unsigned int ms;

	if (!t->tag_secs)
		return false;
	if (!t->tag_armed) {
		t->tag_armed = true;
		t->tag_start = jiffies;
		t->tag_until = jiffies + t->tag_secs * HZ;
	}
	if (time_before(jiffies, t->tag_until)) {
		t->forced++;
		t->tag_last = jiffies;
		return true;
	}
	if (t->forced && !t->tag_reported) {
		t->tag_reported = true;
		ms = jiffies_to_msecs(t->tag_last - t->tag_start);
		dev_info(&beada->udev->dev,
			"test_fail: %u forced failures in %u.%01u s\n",
			t->forced, ms / 1000, (ms % 1000) / 100);
	}
	return false;
}

static void beada_test_short(struct beada_device *beada, int *actual)
{
	if (!beada->test.short_left)
		return;
	beada->test.short_left--;
	*actual = beada->draw_len - 1;
}

static bool beada_test_nobackoff(struct beada_device *beada)
{
	return beada->test.nobackoff;
}
#else
static inline void beada_test_init(struct beada_device *beada) { }
static inline bool beada_test_probe_fail(struct beada_device *beada,
					 int attempt) { return false; }
static inline bool beada_test_tag_fail(struct beada_device *beada) { return false; }
static inline void beada_test_short(struct beada_device *beada, int *actual) { }
static inline bool beada_test_nobackoff(struct beada_device *beada) { return false; }
#endif

typedef struct _GEOMETRIC_MODE {
	unsigned char id;
	GEOMETRIC_PARA para;
} GEOMETRIC_MODE;

static GEOMETRIC_MODE santa_claus[] = {
	{MODEL_2, {"2", 480, 480, 0, 1, 53, 53}},
	{MODEL_2W, {"2W", 480, 480, 0, 1, 70, 70}},
	{MODEL_3, {"3", 320, 480, 0, 1, 40, 62}},
	{MODEL_4, {"4", 480, 800, 0, 1, 56, 94}},
	{MODEL_3C, {"3C", 480, 320, 0, 1, 62, 40}},
	{MODEL_4C, {"4C", 800, 480, 0, 1, 94, 56}},
	{MODEL_5C, {"5C", 800, 480, 0, 1, 108, 65}},
	{MODEL_5, {"5", 800, 480, 0, 1, 108, 65}},
	{MODEL_5T, {"5T", 800, 480, 0, 1, 108, 65}},
	{MODEL_5S, {"5S", 480, 854, 0, 1, 62, 110}},
	{MODEL_6, {"6", 480, 1280, 0, 1, 60, 161}},
	{MODEL_6C, {"6C", 1280, 480, 0, 1, 161, 60}},
	{MODEL_6S, {"6S", 1280, 480, 0, 1, 161, 60}},
	{MODEL_7C, {"7C", 800, 480, 0, 1, 62, 110}},
	{MODEL_7S, {"7S", 1280, 400, 0, 1, 190, 59}},
	{MODEL_8, {"8", 480, 1920, 0, 1, 54, 219}},
	{MODEL_Y, {"Y", 480, 1920, 0, 1, 54, 219}},
	{MODEL_11, {"11", 440, 1920, 0, 1, 58, 253}},
	{MODEL_X, {"X", 440, 1920, 0, 1, 58, 253}},
	{MODEL_9, {"9", 462, 1920, 0, 1, 55, 226}},
	{MODEL_Z, {"Z", 462, 1920, 0, 1, 55, 226}}
};

static int find_optimize(unsigned char id)
{
	for (int i=0; i<sizeof(santa_claus)/sizeof(GEOMETRIC_MODE); i++) {
		if (santa_claus[i].id == id)
			return i;
	}

	return -1;
}

/*
 * Send a Panel-Link stream tag.  The tag is built in its own buffer: it must
 * never be built in draw_buf, which holds the pixel data for this frame.
 */
static int beada_send_tag(struct beada_device *beada, const char* cmd)
{
	int ret;
	unsigned int len, len1 = 0;

	len = CMD_SIZE;

	/* prepare tag header */
	ret = fillPLStart(beada->tag_buf, &len, cmd);
	if (ret) {
		dev_err_ratelimited(&beada->udev->dev, "fillPLStart() error %d\n", ret);
		return -EIO;
	}

	/* send request */
	if (beada_test_tag_fail(beada))
		ret = -ETIMEDOUT;
	else
		ret = usb_bulk_msg(beada->udev,
				usb_sndbulkpipe(beada->udev, beada->data_snd_ept),
				beada->tag_buf, len, &len1, CMD_TIMEOUT);

	if (ret || len != len1) {
		dev_err_ratelimited(&beada->udev->dev, "usb_bulk_msg() error %d\n", ret);
		return -EIO;
	}

	return 0;
}

/*
 * Send one Panel-Link END before the first stream tag after a probe.  A module
 * reload restarts the stream mid-frame and the panel keeps its old scanline
 * origin, so the image is shifted until a replug; an END first lets the new
 * START begin a clean stream (measured on a 5C: 4 of 4 reloads without it
 * shifted, 2 of 2 with it were clean).  It does not repair a panel that is
 * already shifted; only a replug does.  fillPLEnd leaves the format string
 * unset, so the buffer is cleared first.
 */
static void beada_send_end(struct beada_device *beada)
{
	unsigned int len = CMD_SIZE, len1 = 0;
	int ret;

	memset(beada->tag_buf, 0, CMD_SIZE);
	ret = fillPLEnd(beada->tag_buf, &len);
	if (!ret)
		ret = usb_bulk_msg(beada->udev,
				usb_sndbulkpipe(beada->udev, beada->data_snd_ept),
				beada->tag_buf, len, &len1, CMD_TIMEOUT);
	if (ret || len1 != len)
		dev_err_ratelimited(&beada->udev->dev, "stream end error %d\n", ret);
}

/* One panel info request: send GET_PANEL_INFO on the misc endpoint, read the reply. */
static int beada_get_info(struct beada_device *beada, int attempt)
{
	int ret;
	unsigned int len, len1 = 0;

	if (beada_test_probe_fail(beada, attempt))
		return -ETIMEDOUT;

	len = CMD_SIZE;
	memset(beada->cmd_buf, 0, CMD_SIZE);

	// prepare statuslink command
	ret = fillSLGetInfo(beada->cmd_buf, &len);
	if (ret) {
		dev_err_ratelimited(&beada->udev->dev, "fillSLGetInfo() error %d\n", ret);
		return -EIO;
	}

	/* send request */
	ret = usb_bulk_msg(beada->udev,
			usb_sndbulkpipe(beada->udev, beada->misc_snd_ept),
			beada->cmd_buf, len, &len1, CMD_TIMEOUT);

	if (ret || len1 != len) {
		dev_err_ratelimited(&beada->udev->dev, "usb_bulk_msg() write error %d\n", ret);
		return -EIO;
	}

	/* read value */
	len += sizeof(STATUSLINK_INFO);
	ret = usb_bulk_msg(beada->udev,
			usb_rcvbulkpipe(beada->udev, beada->misc_rcv_ept),
			beada->cmd_buf, len, &len1,
			DATA_TIMEOUT);
	if (ret || len1 != len) {
		dev_err_ratelimited(&beada->udev->dev, "usb_bulk_msg() read error %d\n", ret);
		return -EIO;
	}

	/* retrive BeadaPanel device info into a local structure */
	ret = retrivSLGetInfo(beada->cmd_buf, len, &beada->info);
	if (ret) {
		dev_err_ratelimited(&beada->udev->dev, "retrivSLGetInfo() error %d\n", ret);
		return -EIO;
	}

	return 0;
}

int beada_misc_request(struct beada_device *beada)
{
	int ret, attempt;

	/* Check corresponding endpoint number */
	beada->misc_snd_ept = 2;
	beada->misc_rcv_ept = 2;
	beada->data_snd_ept = 1;

	beada->cmd_buf = drmm_kmalloc(&beada->dev, CMD_SIZE, GFP_KERNEL);
	if (!beada->cmd_buf) {
		DRM_DEV_ERROR(&beada->udev->dev, "beada->cmd_buf init failed\n");
		return -ENOMEM;
	}

	beada_test_init(beada);

	/*
	 * A transient timeout must not leave the panel unbound until the next
	 * replug, so the request is retried before the probe gives up.
	 */
	for (attempt = 1; ; attempt++) {
		ret = beada_get_info(beada, attempt);
		if (!ret)
			break;
		if (attempt == BEADA_PROBE_TRIES) {
			dev_err(&beada->udev->dev,
				"panel info request failed %d times, giving up\n",
				attempt);
			return ret;
		}
		dev_warn(&beada->udev->dev,
			"panel info request failed (attempt %d of %d), retrying\n",
			attempt, BEADA_PROBE_TRIES);
		msleep(BEADA_PROBE_GAP_MS);
	}

	/* find parameters for performance optimization. */
	ret = find_optimize(beada->info.os_version);
	if (ret<0) {
		/* fall back to use a regular format, if current device absent in santa_claus. */
		DRM_DEV_INFO(&beada->udev->dev, "find_optimize() failed %d\n", ret);
		beada->geometrics.name = "unknown";
		beada->geometrics.margin = 0;
		beada->geometrics.format = 0;
		beada->geometrics.width = beada->info.screen_resolution_x;
		beada->geometrics.height = beada->info.screen_resolution_y;
		beada->geometrics.width_mm = 0;
		beada->geometrics.height_mm = 0;
	}
	else
		beada->geometrics = santa_claus[ret].para;

	/*
	 * The fallback path above takes the geometry straight from the device.
	 * A zero or absurd value would size every downstream buffer wrongly, so
	 * refuse the device rather than allocating from it.
	 */
	if (beada->geometrics.width == 0 || beada->geometrics.height == 0 ||
	    beada->geometrics.width > BEADA_MAX_DIM ||
	    beada->geometrics.height > BEADA_MAX_DIM) {
		DRM_DEV_ERROR(&beada->udev->dev,
			"invalid panel geometry %ux%u reported by device\n",
			beada->geometrics.width, beada->geometrics.height);
		return -EINVAL;
	}

	return 0;
}

static int beada_buf_copy(void *dst, const struct iosys_map *map, struct drm_framebuffer *fb, struct drm_rect *clip, struct drm_format_conv_state *fmtcnv_state)
{
	int ret;
	unsigned int pitch=0;

	ret = drm_gem_fb_begin_cpu_access(fb, DMA_FROM_DEVICE);
	if (ret)
		return ret;

	drm_fb_xrgb8888_to_rgb565((struct iosys_map *)dst, &pitch, map, fb, clip, fmtcnv_state, false);

	drm_gem_fb_end_cpu_access(fb, DMA_FROM_DEVICE);

	return 0;
}


/* ------------------------------------------------------------------ */
/* beada connector						      */

int beada_conn_get_modes(struct drm_connector *connector)
{
	struct beada_device *beada = to_beada(connector->dev);

	drm_connector_update_edid_property(connector, &beada->s_edid);
	return drm_add_edid_modes(connector, &beada->s_edid);
}

/*
 * Convert the dirty framebuffer and push it to the panel.
 *
 * Both transfers are synchronous.  This runs from the DRM atomic commit tail,
 * which is process context and may sleep, so blocking here is legal; it only
 * stalls this device's own commits, not the primary GPU's.
 *
 * Failed updates are counted: the first logs "Failed to update display", the
 * first success after a failure logs "recovered after N failed updates" (both
 * rate-limited, so a panel that fails every other update cannot flood), and
 * after BEADA_BACKOFF_AFTER failures in a row an update is attempted at most
 * once per BEADA_BACKOFF_INTERVAL, so a stuck panel does not block every
 * commit for the full transfer timeouts.  A skipped update sends nothing; the
 * next attempt re-sends the tag and a full frame.
 */
void beada_fb_mark_dirty(struct drm_framebuffer *fb, const struct iosys_map *map, struct drm_rect *rect, struct drm_format_conv_state *fmtcnv_state)
{
	struct beada_device *beada = to_beada(fb->dev);
	unsigned int width = beada->geometrics.width;
	unsigned int height = beada->geometrics.height;
	char fmtstr[256] = {0};
	int idx, ret, fmt;
	int actual = 0;
	struct drm_rect form = {
		.x1 = 0,
		.x2 = width,
		.y1 = 0,
		.y2 = height,
	};

	if (!drm_dev_enter(fb->dev, &idx))
		return;

	if (beada->fail_count >= BEADA_BACKOFF_AFTER &&
	    !beada_test_nobackoff(beada) &&
	    time_before(jiffies, beada->next_try))
		goto out;

	ret = beada_buf_copy(&beada->dest_map, map, fb, &form, fmtcnv_state);
	if (ret)
		goto err_msg;

	/* (re)send the stream tag whenever the stream has been invalidated */
	if ((beada->old_rect.x1 == 0) &&
		(beada->old_rect.y1 == 0) &&
		(beada->old_rect.x2 == 0) &&
		(beada->old_rect.y2 == 0)) {

		/* module param overrides the per-model default when >= 0 */
		fmt = (panel_format >= 0) ? panel_format : beada->geometrics.format;

		if (fmt)
			snprintf(fmtstr, sizeof(fmtstr), "image/x-raw, format=BGR16, height=%d, width=%d, framerate=0/1", height, width);
		else
			snprintf(fmtstr, sizeof(fmtstr), "video/x-raw, format=RGB16, height=%d, width=%d, framerate=0/1", height, width);

		DRM_DEV_DEBUG(&beada->udev->dev, "Panel-Link tag: %s\n", fmtstr);

		if (beada->end_pending) {
			beada->end_pending = false;
			beada_send_end(beada);
		}

		ret = beada_send_tag(beada, (const char *)fmtstr);
		if (ret)
			goto err_msg;

		beada->old_rect.x1 = 0;
		beada->old_rect.y1 = 0;
		beada->old_rect.x2 = width;
		beada->old_rect.y2 = height;
	}

	/*
	 * A short bulk transfer of the pixel payload is a legal non-error USB
	 * outcome (short packet without URB_SHORT_NOT_OK), so ret can be 0 while
	 * the panel received a torn frame (BUG-028).  It is treated as an error:
	 * the err_msg path invalidates the stream so the next update re-sends the
	 * tag and a full frame.
	 */
	ret = usb_bulk_msg(beada->udev,
			usb_sndbulkpipe(beada->udev, beada->data_snd_ept),
			beada->draw_buf, beada->draw_len, &actual,
			PANELLINK_MAX_DELAY);
	if (!ret)
		beada_test_short(beada, &actual);
	if (!ret && (size_t)actual != beada->draw_len) {
		dev_err_ratelimited(&beada->udev->dev,
			"short pixel transfer %d/%zu bytes\n",
			actual, beada->draw_len);
		ret = -EIO;
	}

err_msg:
	if (ret) {
		/* invalidate the stream so the next update re-sends the tag */
		beada->old_rect.x1 = 0;
		beada->old_rect.y1 = 0;
		beada->old_rect.x2 = 0;
		beada->old_rect.y2 = 0;
		beada->fail_count++;
		if (beada->fail_count == 1)
			dev_err_ratelimited(&beada->udev->dev,
				"Failed to update display %d\n", ret);
		if (beada->fail_count >= BEADA_BACKOFF_AFTER)
			beada->next_try = jiffies + BEADA_BACKOFF_INTERVAL;
	} else if (beada->fail_count) {
		dev_info_ratelimited(&beada->udev->dev,
			"recovered after %u failed updates\n", beada->fail_count);
		beada->fail_count = 0;
	}

out:
	drm_dev_exit(idx);
}

void beada_stop_fb_update(struct beada_device *beada)
{
	/*
	 * Nothing is in flight: every transfer completes before
	 * beada_fb_mark_dirty() returns.  Just invalidate the stream so that
	 * the next enable re-sends the Panel-Link tag.
	 */
	beada->old_rect.x1 = 0;
	beada->old_rect.y1 = 0;
	beada->old_rect.x2 = 0;
	beada->old_rect.y2 = 0;
}

static int beada_edid_block_checksum(u8 *raw_edid)
{
	int i;
	u8 csum = 0, crc = 0;

	for (i = 0; i < EDID_LENGTH - 1; i++)
		csum += raw_edid[i];

	crc = 0x100 - csum;

	return crc;
}

/*
 * A fixed EDID, so userspace sees a named monitor rather than an "unknown"
 * one.  beada_edid_setup() fills in the geometry, the model string and the
 * panel's serial number from what the panel reports at probe.
 */
static struct edid beada_edid = {
	.header		= { 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00 },
	.mfg_id		= { 0x3b, 0x05 },	/* "NXE" */
	.prod_code	= { 0x01, 0x10 },	/* 1001h */
	.serial		= 0xaa55aa55,
	.mfg_week	= 1,
	.mfg_year	= 24,
	.version	= 1,			/* EDID 1.3 */
	.revision	= 3,			/* EDID 1.3 */
	.input		= 0x80,			/* Digital input */
	.features	= 0x0a,			/* Pref timing in DTD 1 */
	.standard_timings = { { 1, 1 }, { 1, 1 }, { 1, 1 }, { 1, 1 },
			      { 1, 1 }, { 1, 1 }, { 1, 1 }, { 1, 1 } },
	.detailed_timings = { {
		.pixel_clock = 3383,
		/* hactive = 848, hblank = 256 */
		.data.pixel_data.hactive_lo = 0x50,
		.data.pixel_data.hblank_lo = 0x00,
		.data.pixel_data.hactive_hblank_hi = 0x31,
		/* vactive = 480, vblank = 28 */
		.data.pixel_data.vactive_lo = 0xe0,
		.data.pixel_data.vblank_lo = 0x1c,
		.data.pixel_data.vactive_vblank_hi = 0x10,
		/* hsync offset 40 pw 128, vsync offset 1 pw 4 */
		.data.pixel_data.hsync_offset_lo = 0x28,
		.data.pixel_data.hsync_pulse_width_lo = 0x80,
		.data.pixel_data.vsync_offset_pulse_width_lo = 0x14,
		.data.pixel_data.hsync_vsync_offset_pulse_width_hi = 0x00,
		/* Digital separate syncs, hsync+, vsync+ */
		.data.pixel_data.misc = 0x1e,
	}, {
		.pixel_clock = 0,
		.data.other_data.type = 0xfd, /* Monitor ranges */
		.data.other_data.data.range.min_vfreq = 59,
		.data.other_data.data.range.max_vfreq = 61,
		.data.other_data.data.range.min_hfreq_khz = 29,
		.data.other_data.data.range.max_hfreq_khz = 32,
		.data.other_data.data.range.pixel_clock_mhz = 4, /* 40 MHz */
		.data.other_data.data.range.flags = 0,
		.data.other_data.data.range.formula.cvt = {
			0xa0, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20 },
	}, {
		.pixel_clock = 0,
		.data.other_data.type = 0xfc, /* Model string */
		.data.other_data.data.str.str = {
			'P', 'r', 'o', 'j', 'e', 'c', 't', 'o', 'r', '\n',
			' ', ' ',  ' ' },
	}, {
		.pixel_clock = 0,
		.data.other_data.type = 0xfe, /* Unspecified text / padding */
		.data.other_data.data.str.str = {
			'\n', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ',
			' ', ' ',  ' ' },
	} },
	.checksum = 0x13,
};

/*
 * Fill a 13-byte EDID text descriptor: the printable-ASCII start of src (at
 * most 12 characters and at most max bytes), then '\n', padded with spaces.
 * EDID text is ASCII; the kernel's isprint() also accepts Latin-1 bytes.
 */
static void beada_edid_text(u8 *dst, const char *src, size_t max)
{
	size_t n = 0;

	memset(dst, ' ', 13);
	while (n < 12 && n < max && src[n] >= 0x20 && src[n] < 0x7f) {
		dst[n] = src[n];
		n++;
	}
	dst[n] = '\n';
}

void beada_edid_setup(struct beada_device *beada)
{
	unsigned int width, height, width_mm, height_mm;

	beada->s_edid = beada_edid;

	width = beada->geometrics.width;
	height = beada->geometrics.height;
	width_mm = beada->geometrics.width_mm;
	height_mm = beada->geometrics.height_mm;

	beada->s_edid.detailed_timings[0].data.pixel_data.hactive_lo = width % 256;
	beada->s_edid.detailed_timings[0].data.pixel_data.hactive_hblank_hi &= 0x0f;
	beada->s_edid.detailed_timings[0].data.pixel_data.hactive_hblank_hi |= \
						((u8)(width / 256) << 4);

	beada->s_edid.detailed_timings[0].data.pixel_data.vactive_lo = height % 256;
	beada->s_edid.detailed_timings[0].data.pixel_data.vactive_vblank_hi &= 0x0f;
	beada->s_edid.detailed_timings[0].data.pixel_data.vactive_vblank_hi |= \
						((u8)(height / 256) << 4);

	beada->s_edid.detailed_timings[0].data.pixel_data.width_mm_lo = \
							width_mm % 256;
	beada->s_edid.detailed_timings[0].data.pixel_data.height_mm_lo = \
							height_mm % 256;
	beada->s_edid.detailed_timings[0].data.pixel_data.width_height_mm_hi = \
					((u8)(width_mm / 256) << 4) | \
					((u8)(height_mm / 256) & 0xf);

	beada_edid_text(beada->s_edid.detailed_timings[2].data.other_data.data.str.str,
		beada->geometrics.name, 12);

	beada_edid_text(beada->s_edid.detailed_timings[3].data.other_data.data.str.str,
		(const char *)beada->info.sn, sizeof(beada->info.sn));

	beada->s_edid.checksum = beada_edid_block_checksum((u8*)&beada->s_edid);
}

/*
 * Allocate the tag and pixel buffers.
 *
 * Both are DRM-managed: they are released automatically when the DRM device
 * goes away, so there is no teardown path to get wrong on disconnect.
 * drmm_kmalloc() is kmalloc-backed and therefore safe to hand to usb_bulk_msg().
 */
int beada_buffers_init(struct beada_device *beada)
{
	beada->old_rect.x1 = 0;
	beada->old_rect.y1 = 0;
	beada->old_rect.x2 = 0;
	beada->old_rect.y2 = 0;
	beada->fail_count = 0;
	beada->end_pending = true;

	beada->draw_len = (size_t)beada->geometrics.width *
			beada->geometrics.height * RGB565_BPP / 8 +
			beada->geometrics.margin;

	beada->tag_buf = drmm_kmalloc(&beada->dev, CMD_SIZE, GFP_KERNEL);
	if (!beada->tag_buf) {
		DRM_DEV_ERROR(&beada->udev->dev, "beada->tag_buf init failed\n");
		return -ENOMEM;
	}

	beada->draw_buf = drmm_kmalloc(&beada->dev, beada->draw_len, GFP_KERNEL);
	if (!beada->draw_buf) {
		DRM_DEV_ERROR(&beada->udev->dev,
			"beada->draw_buf init failed (%zu bytes)\n", beada->draw_len);
		return -ENOMEM;
	}

	iosys_map_set_vaddr(&beada->dest_map, beada->draw_buf);

	return 0;
}

int beada_set_backlight(struct beada_device *beada, int val)
{
	int ret;
	unsigned int len, len1 = 0;

	len = CMD_SIZE;

	// prepare statuslink command
	ret = fillSLSetBL(beada->cmd_buf, &len, val & 0xff);
	if (ret) {
		dev_err_ratelimited(&beada->udev->dev, "fillSLSetBL() error %d\n", ret);
		return -EIO;
	}

	/* send request */
	ret = usb_bulk_msg(beada->udev,
			usb_sndbulkpipe(beada->udev, beada->misc_snd_ept),
			beada->cmd_buf, len, &len1, CMD_TIMEOUT);

	if (ret || len1 != len) {
		dev_err_ratelimited(&beada->udev->dev, "usb_bulk_msg() write error %d\n", ret);
		return -EIO;
	}

	return 0;
}
