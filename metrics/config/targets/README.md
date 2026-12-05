# Generated scrape targets

`make` writes the files here (`make prometheus-targets`, run by the install, start, stop,
update, demo and uninstall targets) from what is installed; Prometheus reads them with
`file_sd_configs` and picks up changes within seconds.

- `pyroscope.json`: Pyroscope's readiness URL, while the profiling stack is installed.
- `examples.json`: the demo app and example apps that are running.

Don't edit them; they are rewritten. Add your own targets in `../prometheus.yml`.
