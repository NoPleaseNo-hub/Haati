package overwatch_app

import "core:math"
import "core:testing"

@(test)
test_parse_proc_stat_cpu_totals :: proc(t: ^testing.T) {
	sample := "cpu  1000 50 300 8000 200 10 40 0 0 0\ncpu0 500 25 150 4000 100 5 20 0 0 0\n"
	tot, idle, ok := parse_proc_stat_cpu_totals(sample)
	testing.expect(t, ok, "should parse aggregate cpu line")
	testing.expect_value(t, tot, u64(9600))
	testing.expect_value(t, idle, u64(8200))

	_, _, bad_ok := parse_proc_stat_cpu_totals("intr 1 2 3\n")
	testing.expect(t, !bad_ok, "missing cpu line should fail")
}

@(test)
test_parse_proc_pid_stat_ticks :: proc(t: ^testing.T) {
	// Include spaces and nested parentheses inside comm (`Haati (Worker #1)`)!
	sample := "4242 (Haati (Worker #1)) S 1 4242 4242 0 -1 4194304 123 0 0 0 250 75 0 0 20 0 16 0 98765 104857600 4096 18446744073709551615 0 0 0\n"
	ticks, rss_pages, ok := parse_proc_pid_stat_ticks(sample)
	testing.expect(t, ok, "should parse stat with nested parens in comm")
	testing.expect_value(t, ticks, u64(325))
	testing.expect_value(t, rss_pages, u64(4096))

	_, _, bad_ok := parse_proc_pid_stat_ticks("broken line")
	testing.expect(t, !bad_ok, "malformed /proc/pid/stat should fail")
}

@(test)
test_parse_proc_meminfo_and_status_rss :: proc(t: ^testing.T) {
	meminfo := "MemTotal:       16777216 kB\nMemFree:         2097152 kB\nMemAvailable:   10485760 kB\nBuffers:          524288 kB\n"
	tot_mb, avail_mb, mok := parse_proc_meminfo_mb(meminfo)
	testing.expect(t, mok, "should parse /proc/meminfo")
	testing.expect(t, math.abs(tot_mb - 16384.0) < 0.01, "MemTotal 16 GiB in MiB")
	testing.expect(t, math.abs(avail_mb - 10240.0) < 0.01, "MemAvailable 10 GiB in MiB")

	status := "Name:\tHaati\nState:\tR (running)\nVmRSS:\t  524288 kB\nThreads:\t12\n"
	rss_mb, rok := parse_proc_status_rss_mb(status)
	testing.expect(t, rok, "should parse VmRSS from /proc/pid/status")
	testing.expect(t, math.abs(rss_mb - 512.0) < 0.01, "VmRSS 512 MiB")
}
