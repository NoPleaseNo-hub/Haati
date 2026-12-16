#+build !windows
package editor

@(private = "package")
_relaunch_has_doppelganger_ram_headroom :: proc() -> bool {
	return true
}
