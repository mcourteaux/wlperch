// Unit tests for gl_failure.odin: reading the NVIDIA versions and the message.
package main

import "core:strings"
import "core:testing"

@(private = "file")
MAPS :: `7fa85c600000-7fa85c7cd000 r-xp 00000000 103:02 1311 /usr/lib64/libEGL.so.1.1.0
7fa85c800000-7fa85c900000 r--p 00000000 103:02 2211 /usr/lib64/libEGL_nvidia.so.620.70.06
7fa85c900000-7fa85ca00000 r-xp 00100000 103:02 2211 /usr/lib64/libEGL_nvidia.so.620.70.06
7fa85cb00000-7fa85cc00000 r-xp 00000000 103:02 2212 /usr/lib64/libnvidia-egl-wayland.so.1.1.24
`

@(private = "file")
NVRM :: `NVRM version: NVIDIA UNIX Open Kernel Module for x86_64  610.57.04  Release Build  (dvs-builder@U22-I3-AF05-32-1)  Wed Jul 29 02:45:17 UTC 2026
GCC version:  gcc version 16.2.1 20260819 (Red Hat 16.2.1-2) (GCC)
`

@(test)
test_nvidia_versions_mismatch :: proc(t: ^testing.T) {
	user, kernel := nvidia_versions(MAPS, NVRM)
	testing.expect_value(t, user, "620.70.06")
	testing.expect_value(t, kernel, "610.57.04")
	body := gl_failure_body("eglGetPlatformDisplay", user, kernel)
	testing.expect(t, strings.contains(body, "620.70.06 is installed, but the kernel still runs 610.57.04"), body)
	testing.expect(t, strings.contains(body, "Reboot"), body)
}

@(test)
test_nvidia_versions_absent :: proc(t: ^testing.T) {
	user, kernel := nvidia_versions("7f-8f r-xp 0 0:0 1 /usr/lib64/libEGL_mesa.so.0.0.0\n", "")
	testing.expect_value(t, user, "")
	testing.expect_value(t, kernel, "")
	body := gl_failure_body("eglInitialize", user, kernel)
	testing.expect(t, strings.has_prefix(body, "eglInitialize failed: OpenGL is not available"), body)
}

@(test)
test_nvidia_versions_match :: proc(t: ^testing.T) {
	user, kernel := nvidia_versions(MAPS, "NVRM version: NVIDIA UNIX x86_64 Kernel Module  620.70.06  Release Build\n")
	testing.expect_value(t, user, kernel)
	body := gl_failure_body("eglCreateContext", user, kernel)
	testing.expect(t, !strings.contains(body, "kernel still runs"), body)
}
