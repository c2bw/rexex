# Method coverage

The Linux x86_64 Rex 1.0.1 isolated server advertised 107 methods on both
revisions 30 and 31. The revision 30 catalog describes the whole server.
The revision 31 catalog corresponds to its selected maximum revision.
See the [negotiation ADR](adr/0001-revision-negotiation.md).

R1 compared fresh captures with the pinned manifests. The method names,
creator inventories and previously pinned argument and result structures
matched after removing descriptive metadata. Capture routing annotations
are separate from native method classification. The capture task currently
enumerates methods and creators. It does not collect native event schemas, so
the separately verified terminal exit event remains in the pinned manifests.

## R1 method backlog and evidence

| Slice | Implemented and exercised | Follow-up gate |
| --- | --- | --- |
| Discovery | Hosts, creators, target lookup and completion, block description and terminal metadata | Extend live host-list evidence to a nonempty configured catalog before claiming coverage of saved remote hosts. |
| Input | Literal terminal paste, physical keys, client labels and keymap discovery, terminal reset and clear | Verify atomic input against a newer authorized server that advertises it. Client key binding execution with custom Lua scripts has separate configuration and authorization requirements. |
| Workspace | Session reorder and detach, pane focus, movement, zoom and ownership, window transfer and cycling, floating layers | Keep connection-wide attachment, bootstrap, undo history, and configured action execution in the deferred group. |
| Terminal reads | Directory listing, stored snapshot chunks, terminal sizing, modes and resume record discovery | Program Resume records were verified with an empty list. Exercise nonempty application-defined records before promising a structured typed record API. |

The live labels below refer to isolated Rex 1.0.1 integration tests. They
cover the specific SDK operations and forms exercised, including the
`test/live/api_coverage_test.exs` suite.
Catalog-only entries have no SDK compatibility claim. A live label covers
the supported wrapper forms. For example, the `block.event` facade covers
paste and the layer facade covers rectangle arrays.

## Typed facade (19)

- `block.close` (live 30 and 31)
- `com.superlogical.terminal.format` (live 30 and 31)
- `com.superlogical.terminal.process` (live 30 and 31)
- `com.superlogical.terminal.write` (live 30 and 31)
- `help.all` (live 30 and 31)
- `server.status` (live 30 and 31)
- `server.version` (live 30 and 31)
- `server.whoami` (live 30 and 31)
- `session.attach` (live 30 and 31)
- `session.close_window` (live 30 and 31)
- `session.create` (live 30 and 31)
- `session.destroy` (live 30 and 31)
- `session.focus_block` (live 30 and 31)
- `session.focus_window` (live 30 and 31)
- `session.list` (live 30 and 31)
- `session.new_split` (live 30 and 31)
- `session.new_window` (live 30 and 31)
- `session.resize_pane` (live 30 and 31)
- `session.view` (live 30 and 31)

## Typed facade and generated binding (51)

- `block.event` (live 30 and 31)
- `block_creator.list` (live 30 and 31)
- `client.inspect` (live 30 and 31)
- `client.key` (live 30 and 31)
- `client.keymap` (live 30 and 31)
- `client.list` (live 30 and 31)
- `client.set_label` (live 30 and 31)
- `com.superlogical.terminal.blob_read` (live 30 and 31)
- `com.superlogical.terminal.clear` (live 30 and 31)
- `com.superlogical.terminal.input_mode` (live 30 and 31)
- `com.superlogical.terminal.list_dir` (live 30 and 31)
- `com.superlogical.terminal.modes` (live 30 and 31)
- `com.superlogical.terminal.ports` (live 30 and 31)
- `com.superlogical.terminal.program_resume_records` (live 30 and 31)
- `com.superlogical.terminal.program_status` (live 30 and 31)
- `com.superlogical.terminal.pwd` (live 30 and 31)
- `com.superlogical.terminal.reset` (live 30 and 31)
- `com.superlogical.terminal.resize` (live 30 and 31)
- `com.superlogical.terminal.size` (live 30 and 31)
- `com.superlogical.terminal.title` (live 30 and 31)
- `hosts.list` (live 30 and 31)
- `session.close_layer` (live 30 and 31)
- `session.describe_block` (live 30 and 31)
- `session.detach` (live 30 and 31)
- `session.detach_block` (live 30 and 31)
- `session.disown_block` (live 30 and 31)
- `session.float_block` (live 30 and 31)
- `session.focus_direction` (live 30 and 31)
- `session.focus_next_pane` (live 30 and 31)
- `session.focus_next_window` (live 30 and 31)
- `session.focus_previous_pane` (live 30 and 31)
- `session.focus_previous_window` (live 30 and 31)
- `session.list_blocks` (live 30 and 31)
- `session.list_clients` (live 30 and 31)
- `session.lower_layer` (live 30 and 31)
- `session.move` (live 30 and 31)
- `session.move_block` (live 30 and 31)
- `session.move_window` (live 30 and 31)
- `session.new_layer` (live 30 and 31)
- `session.own_block` (live 30 and 31)
- `session.raise_layer` (live 30 and 31)
- `session.resize_layer` (live 30 and 31)
- `session.set_block_label` (live 30 and 31)
- `session.set_label` (live 30 and 31)
- `session.set_layer_state` (live 30 and 31)
- `session.set_window_label` (live 30 and 31)
- `session.swap_blocks` (live 30 and 31)
- `session.transfer_window` (live 30 and 31)
- `session.zoom_block` (live 30 and 31)
- `target.complete` (live 30 and 31)
- `target.resolve` (live 30 and 31)

## Owned infrastructure helpers (2)

- `com.superlogical.terminal.download_begin` (live 30 and 31)
- `session.new_block` (live 30 and 31)

## Experimental transport (1)

- `data.connect` (live 30 and 31)

## Advanced or application-specific handoffs (13)

- `block.method` (catalog only) — generic creator dispatch through the existing raw escape hatch
- `client.action` (catalog only) — arbitrary configured actions require a separate ownership and allowlist design
- `client.perform` (catalog only) — client-side execution requires an explicit action registration and delivery lifecycle
- `client.reply` (catalog only) — part of the client-side action ownership protocol
- `client.set_script` (catalog only) — installs executable configuration on the control connection
- `client.undo_close` (catalog only) — restores objects from connection history and needs an explicit undoable-close contract
- `com.superlogical.onboarding.set_step` (catalog only) — Rex application onboarding
- `com.superlogical.onboarding.state` (catalog only) — Rex application onboarding
- `com.superlogical.terminal.set_theme` (catalog only) — presentation configuration rather than terminal control
- `focus_history.reverse` (catalog only) — focus history can cross sessions and windows
- `session.attach_all` (catalog only) — changes connection-wide attachment and event delivery policy
- `session.bootstrap` (catalog only) — first-request-only connection setup requires explicit lifecycle integration
- `session.help` (catalog only) — native developer discovery is available through RexEx.Schema

## Privileged or deferred (21)

- `com.superlogical.fs.download_begin` (catalog only)
- `com.superlogical.fs.upload_begin` (catalog only)
- `com.superlogical.terminal.clipboard_read` (catalog only)
- `com.superlogical.terminal.upload_begin` (catalog only)
- `com.superlogical.tunnel.info` (catalog only)
- `hosts.put` (catalog only)
- `hosts.remove` (catalog only)
- `server.apple.grant_file_access` (catalog only)
- `server.apple.privacy_status` (catalog only)
- `server.config_reload` (catalog only)
- `server.pairing.close` (catalog only)
- `server.pairing.confirm` (catalog only)
- `server.pairing.open` (catalog only)
- `server.pairing.reject` (catalog only)
- `server.pairing.remove` (catalog only)
- `server.stop` (catalog only)
- `server.tailscale.disable` (catalog only)
- `server.tailscale.enable` (catalog only)
- `server.tailscale.login` (catalog only)
- `server.tailscale.logout` (catalog only)
- `server.tailscale.rename` (catalog only)

## Documented beyond the tested catalog

The public API documents `com.superlogical.terminal.input` for one ordered
write containing text, paste, and key parts. Rex 1.0.1 omitted this method
from both native catalogs and returned `method_not_found` on both revisions.
`Terminals.paste/3` and `Clients.key/4` use the wire contracts verified on
Rex 1.0.1. Consecutive calls do not provide an atomic input group.
[Official Rex Server API](https://www.superlogical.com/rex/docs/reference/api),
[official Rex Lua API](https://www.superlogical.com/rex/docs/reference/lua).
