# screen

Static musl build of GNU Screen 5.0.3, the full-screen window manager
(terminal multiplexer), with a bundled static ncurses 6.6.

## Shipped

- `/usr/bin/screen` (static musl, no `PT_INTERP`)
- `/usr/share/man/man1/screen.1`
- `/usr/share/screen/utf8encodings/*` (the upstream UTF-8 width/combining
  tables; `cp utf8encodings/??` from `make install_bin`)

## Build configuration

- `--disable-pam`: no PAM stack is shipped in the image, and the static musl
  build has no libpam.
- `--disable-utmp`: the image does not maintain `utmpx` records; screen works
  without them.
- `--disable-telnet` and `--disable-socket-dir`: no built-in telnet driver and
  no global `/run/screen` socket directory. Sockets live in `$HOME/.screen`,
  so the binary is installed without the upstream setuid bit and a user can
  only attach to their own sessions.
- `--with-system_screenrc=/etc/screenrc`: the file is optional at runtime;
  this package does not ship one.

## Terminfo

The payload does not ship a terminfo database. ncurses is configured with
compiled-in fallback entries (`ansi dumb linux screen screen-256color tmux
tmux-256color vt100 xterm xterm-256color`), so screen can start on those
`$TERM` values without `/usr/share/terminfo`. Programs started inside screen
see `TERM=screen` and resolve it from the same database: today `nano` ships
the screen entries, and a shared terminfo package is the right long-term
owner for a complete database.
