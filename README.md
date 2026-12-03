# System monitor

A minimal CPU, GPU, memory, and storage readout for the Omarchy top bar, with a telemetry popup.

The probe reads `/proc`, `/sys`, and the root filesystem. It does not change system settings.

## Install

```sh
omarchy plugin add https://github.com/mivor7/omarchy-stats.git --enable
```

## Remove

```sh
omarchy plugin remove io.github.mivor7.stats
```

Removal deletes the installed plugin directory. It does not change other bar widgets or system configuration.

## Usage

- Left click opens and closes the telemetry popup.
- Middle click opens `btop`.
- The storage row in the popup opens `mcdu`.

The refresh interval defaults to 2 seconds. Change `intervalSec` in the plugin's shell settings. The allowed range is 1 to 15 seconds.

GPU support covers Intel i915/xe residency, AMD `gpu_busy_percent`, and NVIDIA (proprietary driver) through NVML (`libnvidia-ml.so.1`, loaded with `ctypes`).

## Dependencies

- Python 3, from the standard library only
- `btop` and `mcdu`, only for the optional launch actions

## License

MIT. See [LICENSE](LICENSE).
