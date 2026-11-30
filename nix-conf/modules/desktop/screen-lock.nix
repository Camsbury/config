{ config, pkgs, ... }:

# Screen locking, three cooperating pieces:
#
#   xss-lock     the logind bridge. Runs the locker on `loginctl lock-session`
#                and, crucially, holds a sleep inhibitor until the locker is up
#                before suspend (--transfer-sleep-lock), so no unlocked frame
#                flashes on wake. It also locks when the X screensaver
#                activates (the X server's built-in `xset s 600` timeout), our
#                guaranteed 10-minute fallback lock.
#   i3lock-color the locker itself: a themed ring + clock over a static
#                background image (PAM auth via the `login` service). Driven by
#                the lock script below.
#   xidlehook    the primary idle timer. Locks after 5 min idle, then blanks the
#                monitor via DPMS 5 min after that (second chained timer), BUT
#                skips both while a fullscreen app runs or audio plays, so
#                video/music aren't interrupted. It reads the X screensaver idle
#                counter, so the `xset s` timeout above must stay non-zero (never
#                `xset s off`). NOTE: `xset dpms` is a SEPARATE subsystem from
#                the `xset s` screensaver counter, so the DPMS timer does not
#                touch the idle counter xidlehook relies on.
#
# Caffeine (ck/caffeinate in emacs-conf) is the same chain with a longer lock
# delay, not a disabled one: a second unit, `xidlehook-caffeinated`, locks
# after an hour instead of 5 min. The two units conflict, so starting one stops
# the other, and each unit sets the X screensaver and DPMS fallbacks it expects
# in ExecStartPre. The chain therefore always ends in a lock and a blanked
# panel, even when caffeine is forgotten overnight (an OLED with a static image
# lit all night is the failure this prevents). Only the normal unit is wanted
# by the session target, so every login starts decaffeinated.
#
# Manual lock is `loginctl lock-session` (see ck/lock-screen in emacs-conf),
# routed through xss-lock so there is a single locker of record.
#
# The lock script also pauses dunst (`dunstctl set-paused`) for the locked
# span, so no notification content paints on the lock screen; queued
# notifications pop on unlock. Restored via an EXIT trap so a crashed locker
# never strands dunst paused.
#
# While locked, the lock script also holds the X DPMS timeouts at
# `blankAfter` (the i3lock man page's DPMS wrapper), so any lock, idle or
# manual, blanks after that much idle with no xidlehook gate in the way, and
# a stray input that wakes a locked panel re-blanks it just as soon. The
# same EXIT trap restores the running chain's timeouts on unlock.
#
# idle-trace (scripts/idle-trace.py) logs, every 5 s, what the chain above
# reads: the idle counter, screensaver and DPMS state, xidlehook's gates,
# the lock, and raw input per device. It keeps about a day of files under
# ~/.local/state/idle-trace/; read them after a screen that would not lock
# or blank. xidlehook's fullscreen gate walks the WHOLE window tree, so a
# fullscreen window hidden on another workspace silences the chain.
#
# Media keys while locked are NOT handled here. i3lock-color grabs the X
# keyboard, so EXWM's media bindings die while locked; the fix lives in
# media-keys.nix, which reads evdev below X and works regardless of the grab.

let
  # Shared doom-molokam palette + wallpaper from the ck.theme module
  # (modules/desktop/theme.nix), so the lock screen and the login greeter
  # paint one palette over one background. `palette` maps each `:name` to its
  # first (GUI) hex WITHOUT the leading '#'; a palette rename fails the build
  # loudly at the use site. Colors feed i3lock-color as RRGGBBAA (an alpha
  # byte is appended at each use site below). The wallpaper is already
  # pure-black and panel-sized, so `--fill` below just no-ops (a guard for odd
  # panel sizes).
  wallpaper = config.ck.theme.wallpaper;
  palette = config.ck.theme.palette;

  bg = palette.bg; # base black: inside circle
  fg = palette.fg; # foreground text: clock/date
  grey = palette.grey; # idle ring
  green = palette.green; # verifying
  blue = palette.blue; # verify text
  red = palette.red; # wrong
  magenta = palette.magenta; # keypress highlight
  yellow = palette.yellow; # backspace highlight
  violet = palette.violet; # separators

  # Seconds of idle before a locked screen blanks. Both idle chains blank
  # this long after their lock, and the lock script holds the X DPMS
  # timeouts at this value while the locker is up.
  blankAfter = 300;

  # The locker command. Adapted from xss-lock's shipped
  # transfer-sleep-lock-i3lock.sh: with a sleep-lock fd we run i3lock-color in
  # its forking mode (no -n), close the fd once it has grabbed the screen to
  # release the suspend inhibitor, then poll until it exits. NOTE: the binary
  # is `i3lock-color`, so pkill must match that exact name, not `i3lock`.
  lockCmd = pkgs.writeShellScript "i3lock-color-lock" ''
    set -u
    i3lock="${pkgs.i3lock-color}/bin/i3lock-color"
    pkill="${pkgs.procps}/bin/pkill"
    sleep="${pkgs.coreutils}/bin/sleep"
    dunstctl="${pkgs.dunst}/bin/dunstctl"
    xset="${pkgs.xset}/bin/xset"
    awk="${pkgs.gawk}/bin/awk"

    # Pause dunst for the whole locked span so no notification content paints on
    # the lock screen. Paused notifications queue and pop on unlock (and stay in
    # history); nothing is lost. `|| true` keeps a dunst/D-Bus hiccup from
    # aborting the locker.
    #
    # Hold the X DPMS timeouts at `blankAfter` while locked: the i3lock man
    # page's DPMS wrapper. Any input wakes the panel, even a stray mouse
    # twitch, and the X server re-blanks it after this many idle seconds
    # instead of the chain's longer unlocked fallback. The saved timeouts
    # are whatever the running chain set, so the restore suits either chain.
    #
    # The EXIT trap undoes both however we leave (normal exit, or TERM/INT
    # from xss-lock), so a crashed locker strands neither. EXIT is a
    # different trap slot from the per-branch TERM/INT traps below.
    dpms_saved=$("$xset" q | "$awk" '/Standby:/ {print $2, $4, $6}')
    restore() {
      "$dunstctl" set-paused false || true
      if [[ -n $dpms_saved ]]; then
        # shellcheck disable=SC2086 # three separate timeout words
        "$xset" dpms $dpms_saved || true
      fi
    }
    trap restore EXIT
    "$dunstctl" set-paused true || true
    "$xset" +dpms dpms ${toString blankAfter} ${toString blankAfter} \
      ${toString blankAfter} || true

    opts=(
      --image=${wallpaper} --fill --color=${bg}ff
      --clock --indicator
      --radius=110 --ring-width=8
      --inside-color=${bg}cc
      --ring-color=${grey}ff
      --insidever-color=${bg}cc
      --ringver-color=${green}ff
      --insidewrong-color=${bg}cc
      --ringwrong-color=${red}ff
      --line-uses-inside
      --keyhl-color=${magenta}ff
      --bshl-color=${yellow}ff
      --separator-color=${violet}ff
      --verif-color=${blue}ff
      --wrong-color=${red}ff
      --time-color=${fg}ff
      --date-color=${fg}ff
      --time-str=%H:%M
      --date-str=%A %B %-d
      --time-size=48
      --date-size=20
      --verif-text=verifying...
      --wrong-text=nope
      --noinput-text=
      --pointer=default
    )

    kill_locker() { "$pkill" -xu "$EUID" "$@" i3lock-color; }

    if [[ -e /dev/fd/''${XSS_SLEEP_LOCK_FD:--1} ]]; then
      trap kill_locker TERM INT
      # Forking mode: parent exits once the screen is grabbed. Close the sleep
      # lock fd in the child so it is not inherited.
      "$i3lock" "''${opts[@]}" {XSS_SLEEP_LOCK_FD}<&-
      # Only copy of the fd left is ours; close it to signal ready-to-sleep.
      exec {XSS_SLEEP_LOCK_FD}<&-
      while kill_locker -0; do "$sleep" 0.5; done
    else
      trap 'kill %%' TERM INT
      "$i3lock" --nofork "''${opts[@]}" &
      wait
    fi
  '';

  # Blank the monitor via DPMS. i3lock-color has no DPMS of its own, so nothing
  # drops the video signal while locked and the panel stays fully powered (clock
  # just sitting there). This forces the signal off so the monitor enters its
  # own hardware power-save/idle state, the same "no signal" sleep it reaches on
  # its own; any keypress or mouse move wakes it back up. `+dpms` first in case
  # DPMS is disabled on the server, since `force off` is a no-op when it is.
  dpmsOff = pkgs.writeShellScript "dpms-off" ''
    ${pkgs.xset}/bin/xset +dpms
    ${pkgs.xset}/bin/xset dpms force off
  '';

  idleTrace = pkgs.writers.writePython3 "idle-trace" {
    libraries = [ pkgs.python3Packages.xlib ];
  } (builtins.readFile ../../../scripts/idle-trace.py);

  # One idle chain per lock delay. `lockAfter` seconds of idle lock the session;
  # `blankAfter` more seconds blank the panel. The X server's own screensaver
  # (xss-lock's fallback lock) and DPMS timers are set to fire `blankAfter`
  # seconds after the xidlehook lock, so xidlehook, with its fullscreen/audio
  # guards, always gets the first shot and the X fallbacks only cover a dead
  # xidlehook. Setting them in ExecStartPre keeps every fallback in one place
  # and re-asserts the normal values on each login.
  mkIdleChain =
    {
      description,
      lockAfter,
      blankAfter,
    }:
    let
      fallback = toString (lockAfter + blankAfter);
      setFallbacks = pkgs.writeShellScript "idle-fallbacks-${fallback}" ''
        ${pkgs.xset}/bin/xset s ${fallback}
        ${pkgs.xset}/bin/xset dpms ${fallback} ${fallback} ${fallback}
      '';
    in
    {
      inherit description;
      partOf = [ "graphical-session.target" ];
      serviceConfig = {
        Type = "simple";
        ExecStartPre = "${setFallbacks}";
        ExecStart = "${pkgs.xidlehook}/bin/xidlehook --not-when-fullscreen --not-when-audio --timer ${toString lockAfter} '${pkgs.systemd}/bin/loginctl lock-session' '' --timer ${toString blankAfter} '${dpmsOff}' ''";
        Restart = "always";
        RestartSec = "2s";
      };
    };
in
{
  environment.systemPackages = [
    pkgs.xidlehook
  ];

  # Installs i3lock-color AND, via nixpkgs' pam.nix, creates the
  # `security.pam.services.i3lock` / `i3lock-color` PAM stacks (unix password
  # auth). Without this there is no /etc/pam.d/i3lock, so pam_start fails and
  # you cannot unlock. The locker binary authenticates against the `i3lock`
  # PAM service.
  programs.i3lock = {
    enable = true;
    package = pkgs.i3lock-color;
  };

  programs.xss-lock = {
    enable = true;
    lockerCommand = "${lockCmd}";
    extraOptions = [ "--transfer-sleep-lock" ];
  };

  # Never let xss-lock die permanently. It lives in the persistent `--user`
  # manager, but its X connection belongs to ONE graphical session; when that
  # session is torn down (a `ck/restart-display-manager`, the usual recovery
  # when the monitor won't wake, or any DM restart) xss-lock SIGABRTs on the
  # lost X connection. systemd then restarts it, but every retry during the
  # ~20s teardown + greeter-handover window hits "Authorization required, but no
  # authorization protocol specified": there is no connectable X yet. A bounded
  # start limit (even a widened one) burns its whole budget inside that window
  # and lands the unit in `failed (start-limit-hit)` for good, so the lock
  # binding silently no-ops (loginctl lock-session has no listener) until a
  # manual `reset-failed && restart`. Disabling the rate limiter entirely
  # (StartLimitIntervalSec=0) lets Restart=always keep retrying calmly every 2s
  # and reconnect the instant the new session's X + fresh ~/.Xauthority are
  # ready. Worst case it retries a dozen times harmlessly; it can never get
  # stuck dead. Domain-durable for any X11 box running xss-lock as a user
  # service across session restarts.
  systemd.user.services.xss-lock = {
    startLimitIntervalSec = 0;
    serviceConfig.RestartSec = "2s";
  };

  # Primary idle lock with fullscreen/audio guards. Fires before the X
  # screensaver fallback, and triggers the same single locker path via logind.
  # A second, chained timer blanks the monitor (DPMS off) 300s AFTER the lock
  # fires (xidlehook timers are relative to the previous), i.e. 5 min after lock
  # / 600s total idle. Both timers inherit the fullscreen/audio guards, so a
  # movie or music neither locks nor blanks the screen. DISPLAY is inherited
  # from the graphical session, same as xss-lock.
  systemd.user.services.xidlehook =
    mkIdleChain {
      description = "Idle screen locker (xidlehook -> loginctl lock-session)";
      lockAfter = 300;
      inherit blankAfter;
    }
    // {
      wantedBy = [ "graphical-session.target" ];
      conflicts = [ "xidlehook-caffeinated.service" ];
    };

  # Always-on trace of the idle chain's inputs (see the header). Like
  # xss-lock it holds one session's X connection and dies with it, so the
  # start limit is off and it retries until the next session's X is up.
  systemd.user.services.idle-trace = {
    description = "Trace the X idle counter and the idle-blanking gates";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    path = [
      pkgs.pulseaudio
      pkgs.systemd
    ];
    startLimitIntervalSec = 0;
    serviceConfig = {
      ExecStart = "${idleTrace}";
      Restart = "always";
      RestartSec = "2s";
      Nice = 10;
    };
  };

  # The caffeinated chain: identical guards and locker, but an hour of idle
  # before the lock. Started by ck/caffeinate; starting the normal unit again
  # (ck/decaffeinate, or the next login) stops it through the conflict.
  systemd.user.services.xidlehook-caffeinated =
    mkIdleChain {
      description = "Idle screen locker, caffeinated (lock after an hour)";
      lockAfter = 3600;
      inherit blankAfter;
    }
    // {
      conflicts = [ "xidlehook.service" ];
    };
}
