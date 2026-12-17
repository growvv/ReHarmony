#define _GNU_SOURCE
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef EGL_PLATFORM_DEVICE_EXT
#define EGL_PLATFORM_DEVICE_EXT 0x313F
#endif
#ifndef EGL_PLATFORM_SURFACELESS_MESA
#define EGL_PLATFORM_SURFACELESS_MESA 0x31DD
#endif
#ifndef EGL_PLATFORM_GBM_KHR
#define EGL_PLATFORM_GBM_KHR 0x31D7
#endif

typedef EGLDisplay (*PFN_eglGetPlatformDisplayEXT)(EGLenum, void *, const EGLint *);
typedef EGLBoolean (*PFN_eglQueryDevicesEXT)(EGLint, EGLDeviceEXT *, EGLint *);
typedef const char *(*PFN_eglQueryDeviceStringEXT)(EGLDeviceEXT, EGLint);
typedef __eglMustCastToProperFunctionPointerType (*PFN_eglGetProcAddress)(const char *);

static PFN_eglGetProcAddress real_eglGetProcAddress = NULL;
static PFN_eglGetPlatformDisplayEXT real_eglGetPlatformDisplayEXT = NULL;

static const char *get_gpu_mode(void) {
    const char *m = getenv("REHARMONY_GPU_MODE");
    return (m && *m) ? m : "auto";
}

static int get_gpu_index(void) {
    const char *idx = getenv("REHARMONY_GPU_INDEX");
    if (!idx || !*idx) return 0;
    int v = atoi(idx);
    return v >= 0 ? v : 0;
}

/* In sw or nvidia-device mode, skip GBM probing so we take the clean surfaceless/device path. */
void *gbm_create_device(int fd) {
    const char *mode = get_gpu_mode();
    if (strcmp(mode, "sw") == 0 || strcmp(mode, "nvidia") == 0) {
        fprintf(stderr, "[reharmony-egl] skipping GBM probe (REHARMONY_GPU_MODE=%s)\n", mode);
        return NULL;
    }
    static void *(*real_gbm_create_device)(int) = NULL;
    if (!real_gbm_create_device) {
        real_gbm_create_device = dlsym(RTLD_NEXT, "gbm_create_device");
    }
    if (!real_gbm_create_device) return NULL;
    return real_gbm_create_device(fd);
}

static EGLDisplay try_nvidia_device_display(void) {
    if (!real_eglGetProcAddress || !real_eglGetPlatformDisplayEXT) return EGL_NO_DISPLAY;
    PFN_eglQueryDevicesEXT query_devices =
        (PFN_eglQueryDevicesEXT)real_eglGetProcAddress("eglQueryDevicesEXT");
    PFN_eglQueryDeviceStringEXT query_dev_str =
        (PFN_eglQueryDeviceStringEXT)real_eglGetProcAddress("eglQueryDeviceStringEXT");
    if (!query_devices) {
        fprintf(stderr, "[reharmony-egl] eglQueryDevicesEXT unavailable\n");
        return EGL_NO_DISPLAY;
    }

    EGLDeviceEXT devices[16];
    EGLint num_devices = 0;
    if (!query_devices(16, devices, &num_devices) || num_devices <= 0) {
        fprintf(stderr, "[reharmony-egl] no EGL devices found\n");
        return EGL_NO_DISPLAY;
    }

    int target_idx = get_gpu_index();
    int hw_seen = 0;
    EGLDisplay chosen = EGL_NO_DISPLAY;

    for (EGLint i = 0; i < num_devices; i++) {
        const char *exts = query_dev_str ? query_dev_str(devices[i], EGL_EXTENSIONS) : NULL;
        int is_sw = (exts && strstr(exts, "EGL_MESA_device_software") != NULL);
        fprintf(stderr, "[reharmony-egl] device[%d]: sw=%d exts=%s\n",
                i, is_sw, exts ? exts : "(none)");
        if (is_sw) continue;
        if (hw_seen == target_idx) {
            EGLDisplay dpy = real_eglGetPlatformDisplayEXT(EGL_PLATFORM_DEVICE_EXT, devices[i], NULL);
            if (dpy != EGL_NO_DISPLAY) {
                fprintf(stderr, "[reharmony-egl] selected hardware EGL device[%d] (hw_idx=%d)\n",
                        i, hw_seen);
                chosen = dpy;
                break;
            }
        }
        hw_seen++;
    }

    /* Fallback to first hardware device if requested index out of range */
    if (chosen == EGL_NO_DISPLAY && target_idx > 0) {
        for (EGLint i = 0; i < num_devices; i++) {
            const char *exts = query_dev_str ? query_dev_str(devices[i], EGL_EXTENSIONS) : NULL;
            if (exts && strstr(exts, "EGL_MESA_device_software") != NULL) continue;
            EGLDisplay dpy = real_eglGetPlatformDisplayEXT(EGL_PLATFORM_DEVICE_EXT, devices[i], NULL);
            if (dpy != EGL_NO_DISPLAY) {
                fprintf(stderr, "[reharmony-egl] fallback to first hardware EGL device[%d]\n", i);
                chosen = dpy;
                break;
            }
        }
    }
    return chosen;
}

static EGLDisplay reharmony_eglGetPlatformDisplayEXT(
    EGLenum platform, void *native_display, const EGLint *attrib_list) {
    if (!real_eglGetPlatformDisplayEXT && real_eglGetProcAddress) {
        real_eglGetPlatformDisplayEXT =
            (PFN_eglGetPlatformDisplayEXT)real_eglGetProcAddress("eglGetPlatformDisplayEXT");
    }
    if (!real_eglGetPlatformDisplayEXT) return EGL_NO_DISPLAY;

    const char *mode = get_gpu_mode();
    if (platform == EGL_PLATFORM_SURFACELESS_MESA &&
        (strcmp(mode, "nvidia") == 0 || strcmp(mode, "auto") == 0)) {
        EGLDisplay hw_dpy = try_nvidia_device_display();
        if (hw_dpy != EGL_NO_DISPLAY) {
            return hw_dpy;
        }
        if (strcmp(mode, "nvidia") == 0) {
            fprintf(stderr, "[reharmony-egl] WARNING: nvidia GPU requested but unavailable; falling back to surfaceless\n");
        }
    }
    return real_eglGetPlatformDisplayEXT(platform, native_display, attrib_list);
}

__eglMustCastToProperFunctionPointerType eglGetProcAddress(const char *procname) {
    if (!real_eglGetProcAddress) {
        real_eglGetProcAddress = dlsym(RTLD_NEXT, "eglGetProcAddress");
    }
    if (!real_eglGetProcAddress) return NULL;
    if (procname && strcmp(procname, "eglGetPlatformDisplayEXT") == 0) {
        real_eglGetPlatformDisplayEXT =
            (PFN_eglGetPlatformDisplayEXT)real_eglGetProcAddress(procname);
        if (real_eglGetPlatformDisplayEXT) {
            return (__eglMustCastToProperFunctionPointerType)reharmony_eglGetPlatformDisplayEXT;
        }
    }
    return real_eglGetProcAddress(procname);
}

EGLBoolean eglChooseConfig(
    EGLDisplay display, const EGLint *attrs, EGLConfig *configs, EGLint size, EGLint *count) {
    static EGLBoolean (*next)(EGLDisplay, const EGLint *, EGLConfig *, EGLint, EGLint *) = NULL;
    if (!next) next = dlsym(RTLD_NEXT, "eglChooseConfig");
    EGLBoolean result = next(display, attrs, configs, size, count);
    if (!result || !count || *count || !attrs) return result;

    EGLint modified[130];
    int i = 0;
    int has_surface_type = 0;
    while (i < 126 && attrs[i] != EGL_NONE) {
        if (attrs[i] == EGL_SURFACE_TYPE) {
            has_surface_type = 1;
            modified[i] = EGL_SURFACE_TYPE;
            modified[i + 1] = EGL_PBUFFER_BIT;
        } else {
            modified[i] = attrs[i];
            modified[i + 1] = attrs[i + 1];
        }
        i += 2;
    }
    if (i >= 126) return result;
    if (!has_surface_type) {
        modified[i++] = EGL_SURFACE_TYPE;
        modified[i++] = EGL_PBUFFER_BIT;
    }
    modified[i] = EGL_NONE;
    result = next(display, modified, configs, size, count);
    fprintf(stderr, "[reharmony-egl] pbuffer fallback: result=%u count=%d\n", result, *count);
    return result;
}
