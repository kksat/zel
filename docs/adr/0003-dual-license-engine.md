# Dual-license the zel rule engine

The zel repository is GPL-3.0; ZLS is MIT. To keep open the option of
upstreaming the CEL diagnostics engine into ZLS, the engine module
(`src/zel/` — rule loader, fact projection, sem surface, builtin rule
sources) is dual-licensed: GPL-3.0 or MIT, at the recipient's option.
The fork glue and everything entangled with ZLS's build stays GPL-3.0.

This must be decided before external contributors arrive; relicensing
afterward requires consent from every contributor.
