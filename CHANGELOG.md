# Changelog

Changes that haven't been released yet are listed here, and become the notes of the next release. The notes of earlier
releases are on [GitHub Releases](https://github.com/Zesty0wl/hypervisaur/releases).

## Unreleased

- **New virtual machines get less memory by default.** They used to get half of your Mac's memory, such as 32 GB on a Mac
  with 64 GB, and a virtual machine keeps all the memory its system has touched until it stops. They now get a quarter of
  your Mac's memory, but at least 4 GB and at most 8 GB, and never more than half of your Mac's memory: 4 GB on Macs with
  up to 16 GB, 6 GB with 24 GB, and 8 GB with 32 GB or more. You can still give a virtual machine more in its settings.
  Virtual machines you already have keep the memory they have.
- **The MCP server can choose a virtual machine's network.** `create_windows_vm` takes a `network` argument: `nat`, the
  default, to share your Mac's address; `bridge` to join the network of the first interface that can be bridged to when
  the virtual machine starts; or the name of one of your Mac's interfaces, such as `en0`.
- **The MCP server can change a virtual machine's memory, cores and network** with the new `configure_vm` tool. Only the
  settings you give change, and a Windows virtual machine has to be shut down first. Given only a name, it shows the
  virtual machine's settings, what your Mac allows, and the interfaces that can be bridged to.
- Bridged networking that's turned off by your organization, or an interface your Mac doesn't have, is reported when the
  virtual machine is created or changed, rather than when it starts.
- **Settings changed while a virtual machine's window is open are no longer lost.** A window that stayed open after its
  virtual machine shut down started it again with the memory and cores it had when the window opened, and then saved
  those over the new ones. This happened to changes made with `configure_vm`. Now the window picks up the new settings
  when the virtual machine starts, and saving the boot date or the system the agent reports leaves the settings alone.
