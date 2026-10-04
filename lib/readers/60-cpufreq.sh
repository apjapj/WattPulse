#!/usr/bin/env bash
# WattPulse reader: CPU frequency, throttle events and package power.
#
# This exists because a sag number is only meaningful if the load behind it was
# real. A stress test that gets thermally or power limited part way through
# applies less load at the end, so a rail that sagged early and recovered flatters
# itself, and the dashboard would be reporting a comfortable number for a machine
# that is in fact fine. Attribution matters too: "the clocks dropped" is a question
# with three answers, power limit, thermal limit, and the machine simply being
# busy, and they call for different actions.
#
# Everything here is context. A throttled CPU is not a power fault, and a reader
# that cannot see its hardware must fail rather than report zero.
#
# shellcheck disable=SC2034
# A reader fills the PS_* variables for the framework to read after it returns.
# That indirection is the contract, and shellcheck cannot see it.

CPUFREQ_ROOT="${WATTPULSE_CPUFREQ_ROOT:-/sys/devices/system/cpu}"
POWERCAP_ROOT="${WATTPULSE_POWERCAP_ROOT:-/sys/class/powercap}"

read_sysfs_int() { # read_sysfs_int <path> -> PS_VAL when it is an integer
    PS_VAL=""
    [[ -r $1 ]] || return 1
    read -r PS_VAL < "$1" 2>/dev/null || return 1
    [[ $PS_VAL =~ ^-?[0-9]+$ ]] || return 1
    return 0
}

cpufreq_cpu() { # first cpu that publishes a scaling driver
    local d
    for d in "$CPUFREQ_ROOT"/cpu[0-9]*; do
        [[ -d "$d/cpufreq" ]] || continue
        printf '%s' "${d##*/}"
        return 0
    done
    return 1
}

# This reader never stands alone. It publishes no rail and no battery, so on a
# machine with nothing else to measure it has nothing to offer: a desktop with no
# battery in it is not a power supply, and treating its clock ceiling as one would
# report a healthy sample where there is no sample to report.
reader_cpufreq_context_only() { return 0; }

reader_cpufreq_detect() {
    [[ -d $CPUFREQ_ROOT ]] || return 1
    local cpu
    cpu=$(cpufreq_cpu) || return 1
    [[ -r "$CPUFREQ_ROOT/$cpu/cpufreq/scaling_max_freq" ]] || return 1
    [[ -r "$CPUFREQ_ROOT/$cpu/cpufreq/cpuinfo_max_freq" ]]
}

# The package zone, which is the one that matters for a laptop: the package
# throttle counter is shared by every core, so one spinning core would otherwise
# look like the whole package throttling.
#
# Two spellings exist in the tree and neither is universal: a package_throttle
# directory of its own, or the counter sitting inside thermal_throttle. Both are
# checked because reading only one of them finds nothing on about half of kernels.
throttle_path() { # throttle_path <core_throttle_count|package_throttle_count>
    local name=$1 d
    for d in "$CPUFREQ_ROOT"/cpu[0-9]*; do
        if [[ -r "$d/thermal_throttle/$name" ]]; then
            printf '%s' "${d%/cpu[0-9]*}/cpu0/thermal_throttle/$name"
            return 0
        fi
    done
    for d in "$CPUFREQ_ROOT"/cpu[0-9]*; do
        if [[ -r "$d/package_throttle/$name" ]]; then
            printf '%s' "${d%/cpu[0-9]*}/cpu0/package_throttle/$name"
            return 0
        fi
    done
    return 1
}

# The first RAPL zone is package 0, the whole processor.
rapl_energy_path() {
    local d
    for d in "$POWERCAP_ROOT"/intel-rapl:[0-9]; do
        # Subzones 0:0 and 0:1 are cores and uncore; the bare zone is the package.
        [[ -r "$d/energy_uj" ]] || continue
        printf '%s' "$d/energy_uj"
        return 0
    done
    for d in "$POWERCAP_ROOT"/amd-rapl:0 "$POWERCAP_ROOT"/rapl/intel-rapl/intel-rapl:0; do
        [[ -r "$d/energy_uj" ]] || continue
        printf '%s' "$d/energy_uj"
        return 0
    done
    return 1
}

THROTTLE_SEEN_PKG=""
THROTTLE_SEEN_CORE=""
RAPL_SEEN_UJ=""
RAPL_LAST_UJ=0
RAPL_LAST_AT=0
RAPL_POWER_W=0

reader_cpufreq_read() {
    local cpu path max_hz cap_hz cur_hz gov pkg core
    cpu=$(cpufreq_cpu) || return 1
    local dir="$CPUFREQ_ROOT/$cpu/cpufreq"
    local found=false

    if read_sysfs_int "$dir/scaling_max_freq" && read_sysfs_int "$dir/cpuinfo_max_freq"; then
        cap_hz=$PS_VAL
        read_sysfs_int "$dir/scaling_max_freq" || true
        max_hz=$PS_VAL
        found=true
        if (( max_hz < cap_hz )); then
            # The driver has capped the clock below what the hardware can do. That
            # is either a power limit or a thermal one; the counters below say which.
            wp_ctx cpu_max_capped 1
            wp_ctx cpu_max_freq_khz "$max_hz"
            wp_ctx cpu_ceiling_khz "$cap_hz"
        else
            wp_ctx cpu_max_capped 0
            wp_ctx cpu_max_freq_khz "$max_hz"
            wp_ctx cpu_ceiling_khz "$cap_hz"
        fi
    fi

    if read_sysfs_int "$dir/scaling_cur_freq"; then
        wp_ctx cpu_cur_freq_khz "$PS_VAL"
    fi
    if [[ -r "$dir/scaling_governor" ]]; then
        read -r gov < "$dir/scaling_governor" 2>/dev/null || gov=""
        [[ -n $gov ]] && wp_ctx cpu_governor "$gov"
    fi
    if [[ -r "$dir/energy_performance_preference" ]]; then
        read -r gov < "$dir/energy_performance_preference" 2>/dev/null || gov=""
        [[ -n $gov ]] && wp_ctx cpu_epp "$gov"
    fi
    # no_turbo is the firmware's own switch. When it is 1 the clock ceiling is a
    # deliberate cap rather than a fault, which changes what a capped clock means.
    if read_sysfs_int "$CPUFREQ_ROOT/intel_pstate/no_turbo"; then
        wp_ctx cpu_turbo_disabled "$PS_VAL"
    fi

    # Throttle counters are monotonic since boot. Comparing them between readings
    # is what says whether the load test was actually throttled, which is the whole
    # reason this reader exists.
    local pkg_path="" core_path=""
    if pkg_path=$(throttle_path package_throttle_count) && read_sysfs_int "$pkg_path"; then
        if [[ -n $THROTTLE_SEEN_PKG ]]; then
            (( PS_VAL > THROTTLE_SEEN_PKG )) && \
                wp_ctx cpu_package_throttled_now 1 || wp_ctx cpu_package_throttled_now 0
            wp_ctx cpu_package_throttle_delta $(( PS_VAL - THROTTLE_SEEN_PKG ))
        fi
        THROTTLE_SEEN_PKG=$PS_VAL
        wp_ctx cpu_package_throttle_count "$PS_VAL"
    fi
    if core_path=$(throttle_path core_throttle_count) && read_sysfs_int "$core_path"; then
        if [[ -n $THROTTLE_SEEN_CORE ]]; then
            (( PS_VAL > THROTTLE_SEEN_CORE )) && \
                wp_ctx cpu_core_throttled_now 1 || wp_ctx cpu_core_throttled_now 0
            wp_ctx cpu_core_throttle_delta $(( PS_VAL - THROTTLE_SEEN_CORE ))
        fi
        THROTTLE_SEEN_CORE=$PS_VAL
        wp_ctx cpu_core_throttle_count "$PS_VAL"
    fi

    # Package power from RAPL. energy_uj is a cumulative microjoule counter, so a
    # power figure needs two readings and the interval between them.
    local rapl
    if rapl=$(rapl_energy_path) && read_sysfs_int "$rapl"; then
        local now; now=$(date +%s)
        if [[ -n $RAPL_SEEN_UJ ]] && (( PS_VAL > RAPL_SEEN_UJ )) && (( now > RAPL_LAST_AT )); then
            # microjoules over seconds is microwatts, which is milliwatts / 1000.
            RAPL_POWER_W=$(( (PS_VAL - RAPL_SEEN_UJ) / (now - RAPL_LAST_AT) / 1000 ))
            wp_ctx cpu_package_w "$RAPL_POWER_W"
        fi
        RAPL_SEEN_UJ=$PS_VAL
        RAPL_LAST_AT=$now
    fi

    $found || return 1
    return 0
}

# throttle_reason: one word, for the verdict and the payload. The order matters:
# an explicit throttle counter beats a capped clock, because a capped clock is
# also what a power limit looks like and the counters are the kernel admitting it.
#
# The lookups carry the reader prefix because that is how the keys are stored, and
# an unqualified lookup returns empty and reads as "no fault found", which is the
# worst possible direction for this function to fail in.
throttle_reason() {
    if [[ $(wp_ctx_get vcgencmd_under_voltage_now) == 1 ]]; then
        printf 'undervoltage'
        return 0
    fi
    if [[ $(wp_ctx_get vcgencmd_throttled_now) == 1 \
       || $(wp_ctx_get cpufreq_cpu_package_throttled_now) == 1 \
       || $(wp_ctx_get cpufreq_cpu_core_throttled_now) == 1 ]]; then
        printf 'throttled'
        return 0
    fi
    if [[ $(wp_ctx_get cpufreq_cpu_max_capped) == 1 ]]; then
        if [[ $(wp_ctx_get cpufreq_cpu_turbo_disabled) == 1 ]]; then
            printf 'turbo_disabled'
        else
            printf 'clock_capped'
        fi
        return 0
    fi
    printf 'none'
}
