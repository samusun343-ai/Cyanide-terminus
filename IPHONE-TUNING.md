# iPhone tuning (390x844, iPhone 17e / 27.0.1)

Measured from device screenshots (1170x2532 = 390x844pt). The old
values were not unapplied; they matched the screenshots exactly and
were still iPad-premised and mutually inconsistent.

## Stage Manager / Windowed geometry

| Item | Before | After | Why |
|---|---|---|---|
| usable width | 390 (strip ignored) | 378 | default 343 + strip 56 overflowed 390 |
| usable height | 763 (dock ignored) | 691 | dock 72 subtracted |
| default window | 343x626 | 366x676 | side margin 23.4 -> 12, less dead space |
| grid widths | 191/343/374 | 180/366/378 | 180+180+6 gap+12 margin = 378 |
| grid heights | 378/473/747 | 330/500/676 | max stops above dock |
| minimum window | 179x287-290 (two definitions) | 168x260 (one) | clearly below half tile |
| max Phone-app window | = default | 378x747 | largest grid step allowed |
| strip width | 56 (14.4% of width) | 48 | icon-sized |
| corner radius | 28 (8.2% of window) | 20 | iPad ratio class on Phone width |
| edge / inter-item | 8 / 8 | 6 / 6 | matches grid arithmetic |
| onscreen margins | 8 / 4 | 16 / 16 | grabbable, consistent |
| controls offset | 14 / 10 | 10 / 8 | traffic lights ate 27% of a tile |

Landscape: default 660x303 -> ~700x330, grid 360/560/726 x
170/260/346, min 345x141 -> 320x170.

Not geometry: Settings' narrow centered column (~207pt) and floating
iPad tab bars are split-view/trait behaviour. `fakeLaunchFirstParty
AppInPhoneIdiom` does not reach already-running apps; that needs a
relaunch/trait path, verified on device. Read back the
`[STAGEMGR] phone verdict` log line after enabling: if stock enforces
minimums (strip/dock), the readback shows it.

## Network values

- TTL buttons relabelled as experiments on this iPhone's **own**
  initial TTL. They cannot fix tethering detection: a client starting
  at 64 arrives as 63 after forwarding regardless of this setting;
  client-side 65 (arrives 64) or packet rewriting is the mechanism,
  and sysctl does neither. TTL 63 makes this iPhone look forwarded.
- TCP tuning: `fastopen=1` was a downgrade (Darwin default 3),
  `path_mtu_discovery=1` a no-op (default 1), `delayed_ack=0` a
  latency/battery trade-off; all three removed from the bundle.
  Autotune ceilings (8MiB) are now capped at `kern.ipc.maxsockbuf`,
  originals persist before writing, and Probe reads maxsockbuf /
  autotune switches / win_scale_factor. Initial send/recv buffers
  are untouched until Probe records the iOS 27.0.1 defaults.
- Full 5G verdict now includes the 5G SA setter result.
- Measurement still required on device: Probe defaults, per-key
  errno/readback, arrival-TTL at a controlled server, A/B/A speed
  with RAT/band noted. Japanese carrier capacity throttling is QoS
  on the network side; none of this removes it.

## Screen Time passcode

- NSError is read as domain + code, not substring-matched in a
  description.
- Verify: only a clean NO with no error is "wrong PIN". Lockout /
  not-configured / entitlement / XPC errors report **unknown** with
  domain/code, instead of a false mismatch that invites retries
  during lockout.
- Malformed PINs (not exactly 4 digits) are rejected in the UI and
  never sent to the daemon, so they cannot burn attempts.
- Stored-passcode confirmation now states the cross-check can count
  as one failed attempt if the stored value is stale.
- Still open (needs 24A446 binary + device): old Restrictions store
  vs new Settings store separation in UI, Share/Communication Safety
  enum type encodings, same-client readback freshness, verify result
  presentation after a scoped run.
