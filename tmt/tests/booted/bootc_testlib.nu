# A simple nushell "library" for bootc test helpers

# This is a workaround for what must be a systemd bug
# that seems to have appeared in C10S
# TODO diagnose and fill in here
export def reboot [] {
    # Allow more delay for bootc to settle
    sleep 120sec

    tmt-reboot
}

# True if we're running in bcvk with `--bind-storage-ro` and
# we can expect to be able to pull container images from the host.
# See xtask.rs
export def have_hostexports [] {
    $env.BCVK_EXPORT? == "1"
}

# Make the booted image available as `localhost/bootc` for derived builds.
#
# `bootc image copy-to-storage` regenerates every layer from the booted
# deployment, and ostree does not keep file mtimes, so the copy gets new
# layer digests. A later `bootc switch` to an image derived from that copy
# then has to import the whole OS again.
#
# With host storage (`--bind-storage-ro`), the host's `localhost/bootc` is
# the image this VM was installed from, with the original layer digests, so
# switching to a derived image only imports the new layers. Use it when its
# digest matches the booted one, and fall back to copy-to-storage otherwise.
#
# UKI systems also fall back: building a UKI for the derived image runs
# `bootc container ukify` over its rootfs, and reading xattrs from layers on
# the host storage mount fails with EOPNOTSUPP.
export def ensure_base_image [] {
    let booted_st = (bootc status --json | from json).status.booted
    let is_uki = ($booted_st.composefs?.bootType? | default "" | str downcase) == "uki"
    if (have_hostexports) and not $is_uki {
        let booted = $booted_st.image.imageDigest
        let r = do { podman image inspect localhost/bootc --format "{{.Digest}}" } | complete
        let host = $r.stdout | str trim
        if $r.exit_code == 0 and $host == $booted {
            print $"Using localhost/bootc from host storage \(($host)\)"
            return
        }
        print $"Host localhost/bootc does not match booted ($booted) \(got '($host)'\); copying"
    }
    bootc image copy-to-storage
}

# Parse the kernel commandline into a list.
# This is not a proper parser, but good enough
# for what we need here.
export def parse_cmdline []  {
    open /proc/cmdline | str trim | split row " "
}

# If the BOOTC_test_upgrade_image environment variable is set, performs
# an upgrade to that image and reboots on the first boot. On the second
# boot (after the upgrade), verifies we're running the upgraded image
# and returns so the caller can proceed with its tests.
#
# This enables an "upgrade test" flow: boot from a published base image,
# upgrade to the image under test, reboot, then run verification tests.
#
# Note: This uses BOOTC_test_upgrade_image (the image to upgrade *into*),
# which is distinct from BOOTC_upgrade_image (the synthetic upgrade image
# used by existing upgrade tests like test-image-upgrade-reboot).
#
# Returns without doing anything if BOOTC_test_upgrade_image is not set.
export def maybe_upgrade [] {
    use std assert

    let upgrade_image = $env.BOOTC_test_upgrade_image? | default ""
    if $upgrade_image == "" {
        return
    }

    match $env.TMT_REBOOT_COUNT? {
        null | "0" => {
            if not (have_hostexports) {
                error make { msg: "BOOTC_test_upgrade_image is set but host exports (--bind-storage-ro) are not available" }
            }
            # Save the pre-upgrade bootc version so post-upgrade tests
            # can detect known incompatibilities with older versions.
            let pre_ver = (bootc --version | parse "bootc {v}" | get 0.v)
            $pre_ver | save /var/bootc-pre-upgrade-version
            print $"Pre-upgrade bootc version: ($pre_ver)"

            print $"Upgrade image specified: ($upgrade_image)"
            print "Performing upgrade switch..."
            bootc switch --transport containers-storage $upgrade_image
            print "Switch complete, rebooting..."
            tmt-reboot
        },
        "1" => {
            print $"Second boot after upgrade to ($upgrade_image)"
            let st = bootc status --json | from json
            let booted = $st.status.booted.image
            assert equal $booted.image.transport "containers-storage"
            assert equal $booted.image.image $upgrade_image
            print "Upgrade verified, continuing with tests..."
        },
        $o => {
            # For higher reboot counts, just continue - the caller
            # may have its own reboot logic
        },
    }
}
