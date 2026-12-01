# Steinberg UR44 control protocol (as observed 2026-11-13)

Source: live capture of dspMixFx UR44 V2.3.0 talking to a UR44 (firmware BOOT V2.12 / MAIN V2.12)
through Yamaha Steinberg USB Driver 3.1.7 on macOS 27, plus the parameter table extracted from
`MemAPI_UR44.bundle`. The raw capture logs are not published.

Status legend: **confirmed** = seen on the wire and matched to a UI action; **table** = taken from the
app's parameter table, not yet exercised; **open** = not yet understood.

## Transport

- All mixer control is **MIDI SysEx** over CoreMIDI. No custom Core Audio properties or IOKit
  user-client calls are used for control (only standard Core Audio reads at startup). **confirmed**
- The port is a **private** CoreMIDI device named `Steinberg UR44 2` (hidden from normal port lists),
  created by the Yamaha MIDI driver. Properties: `IsBulkDevice=1`, `BulkPorts=1`.
  - device uniqueID `1258496` (= USB location ID `0x133000` + `0x400`; will differ per USB port)
  - entity `Port1` = device uid + 0x10, source = +0x11, destination = +0x12
  - found with `MIDIObjectFindByUniqueID`; a third-party app can open it the same way. **confirmed**
- The public port `Steinberg UR44 Port1` is the hardware's 5-pin MIDI I/O, not the control channel.

## Message framing

Yamaha SysEx: `F0 43 <type> 3E 14 ... F7` (`43` Yamaha, `3E` mixer group, `14` model).

| `<type>` | meaning | status |
|---|---|---|
| `10` | parameter change / data (both directions) | confirmed |
| `30` | request | confirmed |
| `20` | bulk dump request | confirmed (one instance) |
| `00` | bulk dump data (device to host) | confirmed |

### Parameter change (confirmed)

```
F0 43 10 3E 14  01 01  I2 I1 I0  X2 X1 X0  V4 V3 V2 V1 V0  F7
```

- `I2..I0` parameter ID, 7 bits per byte, MSB first (0x0A = `00 00 0A`, 0xAF = `00 01 2F`).
  IDs: `analysis/params.txt` (177 entries, 0x00-0xB0).
- `X2..X0` instance index, same encoding. Instance counts per group (from the state dump):
  `Ch*` 6 (inputs 1-6), `Ha*` 3 (input pairs), `Fx*` channel strip 4, `Morph*` 36 (4 strips x 9
  table points), everything else 1.
- `V4..V0` value as 32-bit two's complement, 7 bits per byte, MSB first.
  Example: -1 = `0F 7F 7F 7F 7F`, 103 = `00 00 00 00 67`.
- Field widths are confirmed from the editor's own serialiser (`ParameterChange::convertSetPrm`:
  two literal `01` bytes, then uint16, uint16, uint32 through `CmdTranslator`), not only from captures.

Related commands found in the same code, **not yet seen on the wire**:
- read one parameter: `ParameterChange::convertGetPrm` -> `... 01 01 <id x3> <index x3> F7` (as a request)
- effect assignment: `ParameterChange::convertFxAssign` -> payload starts `03 08 ...`

Observed examples:

| action | PP | XX | value |
|---|---|---|---|
| MIX 2 mute ch5 off/on (`ChSendMixBus2Onf`, 1 = audible) | 0A | 04 | 1 / 0 |
| MIX 2 solo ch5 (`ChSendMixBus2SoloOnf`) | 08 | 04 | 1 / 0 |
| MIX 2 fader ch5 (`ChSendMixBus2Level`) | 0D | 04 | 0-127, 103 = 0.00 dB, 107 = +1.00 dB, 0 = -inf |
| MIX 2 pan ch5 (`ChSendMixBus2Pan`) | 10 | 04 | -16..+16 (L16..R16), 0 = C |
| phase ch5 (`ChPhaseOnf`) | 02 | 04 | 1 / 0 |
| HPF ch3 (`ChHpfOnf`) | 03 | 02 | 1 / 0 |
| MIX 2 master (`MasterMixBus2Level`) | 1F | 00 | 0x35 = -15.00 dB |
| reverb time (`FxRevTime`) | 42 | 00 | 0.. (0 = 0.289 s) |
| loopback (`PatchLoopbackMode`) | 64 | 00 | 1 / 0 |
| select MIX 1 / MIX 2 tab (`PatchDawMeter` + `PatchMasterMeter`) | 23, 24 | 00 | 0 / 1 |

Notes:
- Solo is implemented by the editor: turning solo on also sends mute changes for other channels.
- Selecting a mix tab only switches which bus the meters show.
- Fader law (all `*Level` parameters, 0-127): 0 = -inf, 1 = -74 dB, 127 = +6 dB, 103 = 0 dB. The full
  table is a string list in `MemAPI_UR44`, extracted to `analysis/fader_table.json` and consistent
  with every point seen on screen. Steps: 2 dB up to -50, 1 dB to -20, 0.5 dB to -10, 0.25 dB above.
- The device does **not** echo parameter changes back.

### Channel-strip insert (confirmed by capture and by read-back)

```
assign : F0 43 10 3E 14  03 08 01 00  C2 C1 C0  PP  F7     PP = 00 -> ChFxInsPrePatch, 01 -> ChFxInsPostPatch
release: F0 43 10 3E 14  03 08 02 00  C2 C1 C0      F7
```

`C` = input channel. The device chooses the strip number (1-4) and gives a linked pair two strips;
the result shows up in `ChFxInsPrePatch` / `ChFxInsPostPatch` in the next state dump. dspMixFx sends
these when the insert power button is clicked.

The fourth byte is the effect kind (from `ParameterChange::convertFxAssign`: `03 08`, then 01/02 for
assign/release, then the kind, the channel, and on assign the position): `00` = channel strip,
`01` = **guitar amp** (`ChGtrFxInsPrePatch` / `...PostPatch` become 1). The guitar amp is only accepted
on an input that is not stereo-linked; on a linked input the command is ignored. Confirmed on input 3
by read-back, then released. Setting `ChPairOnf` on one channel changes its partner too.

### Solo (confirmed by capture)

Solo is editor logic. On solo, dspMixFx sets the `...SoloOnf` flag and rewrites the `...Onf` (mute)
parameters of the mix so only soloed sources are on; on un-solo it writes the previous mutes back.
The device mirrors `Onf`, level and solo changes to the partner of a linked pair by itself.

### Display values

`MemAPI_UR44` holds 40 value-to-text tables (Hz, ms, ratio, dB, type names) behind a descriptor array
at 0x210c0 (table pointer + unit string). Extracted to `analysis/display_types.json`. Which table a
parameter uses is decided in code that was not traced; the mapping in
`UR44Mixer/Scripts/gen_tables.py` is inferred from table size and order.

### Startup sequence (confirmed order, partly decoded)

1. TX `F0 43 10 3E 14 00 04 02 F7`
2. TX `F0 43 30 3E 14 03 09 01 F7` -> RX `F0 43 10 3E 14 03 09 01 00 F7` (repeated; looks like an "editor present" handshake)
3. TX `F0 43 10 3E 14 00 01 "EDITOR\0" "2.3.0\0" F7` (editor identification)
4. TX `F0 43 20 3E 14 01 01 00 00 00 00 03 F7` (request data set 3 = full state)
   -> RX one bulk dump `F0 43 00 3E <count hi> <count lo> 14 01 01 00 00 00 00 03 <packed data> <checksum> F7`
   (3520 bytes, arrives split across packets). See "Full state dump".
5. TX `F0 43 30 3E 14 00 70 02 F7` -> RX `... 00 70 02 00 "BOOT" "V2.12" "MAIN" "V2.12" F7` (firmware versions)
6. TX `F0 43 30 3E 14 02 02 32 7F F7` starts the meter stream; `... 32 00 F7` stops it.

### Full state dump (confirmed, fully decoded)

Decoder: `analysis/state.py <traffic.log>`. It consumes exactly the advertised data length and the
values match the editor's screen and the changes made during the session.

- `count` = 14-bit length of everything between the count bytes and the checksum.
- After the 8 address bytes the data is 7-bit packed: groups of 8 bytes = 7 data bytes followed by
  one byte holding their top bits (bit 6 belongs to the first data byte).
- Unpacked content is two blocks, each with a 32-byte header (16-byte name, ..., big-endian uint32
  length at offset 28):
  - `F_All` - format description. A sequence of groups: `80 01 <count u16>` then entries
    `<id u16> <type> <size>`; type `01` unsigned, `00` signed, `40` string (followed by `<length u16>`).
  - `D_All` - the values, in the order described: for each group, for each parameter, one
    big-endian value per instance.
- Because the dump describes itself, a client does not need a hard-coded layout.
- Sending state to the device (`BulkDump::sendSceneData`) uses the same packing; not captured yet.

### Meters (scale confirmed, assignment mostly confirmed)

`F0 43 10 3E 14 02 02 <44 x 3 bytes> F7`, every 50 ms (the `32` in the start request is likely the
interval). Each 3-byte group is a 21-bit value, MSB first.

- 44 values = 22 meters x (current level, peak hold); the odd slot holds the recent maximum of the
  even slot before it.
- **Scale (confirmed with a 1 kHz tone at -60/-40/-20/-6/0 dBFS; raw log not published):**
  `dBFS = (value - 8192) / 102.4`, i.e. 1024 units per 10 dB, 8192 = full scale, 0 = -80 dBFS or
  below. A 0 dBFS sine read 8172 (-0.2 dB).
- Meter assignment (index = slot / 2):

| meter | signal | status |
|---|---|---|
| 0-5 | inputs 1-6 | 0/1 and 4/5 consistent with behaviour; not driven with a known signal |
| 6, 7 | DAW L/R of the selected mix, **pre-fader**, zero while the DAW channel is muted | confirmed |
| 8, 9 | master L/R of the selected mix, post fader and mute | confirmed by behaviour (zero while master muted, L = R with centre pans) |
| 10, 11 | constant 40959 | open (probably compressor gain reduction, strips 1/2) |
| 12, 13 | constant 3903 | open |
| 14, 15 | tracks inputs 1/2 at a constant +7.2 dB in both mixes | open (probably channel-strip output) |
| 16-21 | always 0 in these captures | open |

- "Selected mix" is set by `PatchDawMeter` / `PatchMasterMeter` (0 = MIX 1, 1 = MIX 2).
- The FX-bus outputs (5/6) have no meter of their own.

## Computer-side audio channels (from Core Audio channel names)

Outputs: 1/2 `Mix 1 L/R`, 3/4 `Mix 2 L/R`, 5/6 `FX Bus L/R`. Inputs: 1-6 `Input 1-6`.
So the Mac already has three separate stereo sends: into MIX 1's DAW channel, into MIX 2's DAW
channel (confirmed with the test tone), and into the reverb. The library's own labels call them
`DAW 1/2` and `DAW 3/4`.

## Things the hardware supports that are easy to miss

- **Loopback** is a real device parameter (`PatchLoopbackMode`, 0x64), exposed in the Setup page.
- Two independent mix buses (MIX 1 / MIX 2), each with level, pan, mute, solo per input and for the
  DAW return, plus a reverb send bus and master per mix.
- `PatchAuxPhoneOutput` (phones source per mix), `PatchFxSend`, `HaInputGain` (input 5/6 level),
  `ChHpfFreq` (5 choices), channel strip (comp + EQ + morph), REV-X, four guitar amp models.

## Not measurable from this Mac so far

The loopback signal does not show on any meter, and command-line tools here get silence from the
UR44's inputs (no microphone permission), so which mix loopback records is still an assumption (MIX 1).

## Editor lock gotcha

dspMixFx coordinates with the Cubase extension through POSIX named semaphores
(`/jp.co.yamaha.ur44.shmutx`, `jp.co.yamaha.ur44.event`, `.async`, `.asyncevt`) and shared memory
`/jp.co.yamaha.ur44.pid_sh`. If an instance is killed instead of quit, stale semaphore counts make
every later launch show "Cannot use USB port; it is being used by another application." until
reboot. `build/semreset` (source `spy/semreset.c`) clears them; run it only with no instance open.

## Tools in this folder

- `spy/urspy.m` - injected logger + UI driver (logs MIDI and Core Audio property calls, takes
  window screenshots, sends synthetic clicks/drags from inside the process).
- `spy/ur <cmd>` - send a command (`wins`, `shot`, `click`, `drag`, `mark`, `quit`).
- `spy/since <mark>` - show non-meter traffic after a mark.
- `tools/tone.swift` (`build/tone`) - plays a sine on chosen output channels at a given dBFS.
- `analysis/tonecal.py`, `analysis/fadercal.py` - pair tone segments / fader moves with meter frames.
- `analysis/state.py` - decodes the full state dump from a log; `analysis/meters.py` - meter statistics.
- `analysis/params.py` - extracts the parameter table to `analysis/params.json` / `params.txt`.
- `build/dspMixFx_UR44.app` - ad-hoc re-signed **copy** of the stock app used for injection.
  The installed app in /Applications is unmodified.

Run the instrumented copy (quit the stock app first):

```sh
mkdir -p capture && URSPY_DIR="$PWD/capture" DYLD_INSERT_LIBRARIES="$PWD/build/urspy.dylib" build/dspMixFx_UR44.app/Contents/MacOS/dspMixFx_UR44
```
