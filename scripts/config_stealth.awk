# Filters the kernel .config before it is embedded for /proc/config.gz (wired in by scripts/integrate.sh).
#
# A stock GKI config has no CONFIG_KSU*, CONFIG_KPM*, CONFIG_NOMOUNT* or CONFIG_BBG* lines at all, so a
# "# CONFIG_KSU is not set" line gives a patched tree away as clearly as "CONFIG_KSU=y". Every such line
# is deleted together with its menu header, and baseband_guard is cut out of CONFIG_LSM.
# Plain POSIX awk only: the Kleaf sandbox does not ship gawk.

function hidden(s) {
	if (s ~ /^(# )?CONFIG_(KSU|KPM|NOMOUNT|BBG)(_[A-Z0-9_]+)?[= ]/)
		return 1
	if (s ~ /^# (end of )?(KernelSU|SukiSU|NoMount|Baseband)/)
		return 1
	return 0
}

{ line[n++] = $0 }

END {
	prev_blank = 0
	for (i = 0; i < n; i++) {
		# three-line menu header:  "#" / "# KernelSU - SUSFS" / "#"
		if (line[i] == "#" && i + 2 < n && line[i + 2] == "#" && hidden(line[i + 1])) {
			i += 2
			continue
		}
		if (hidden(line[i]))
			continue
		if (line[i] ~ /^CONFIG_LSM=/)
			gsub(/,baseband_guard|baseband_guard,/, "", line[i])
		blank = (line[i] == "")
		if (blank && prev_blank)
			continue
		print line[i]
		prev_blank = blank
	}
}
