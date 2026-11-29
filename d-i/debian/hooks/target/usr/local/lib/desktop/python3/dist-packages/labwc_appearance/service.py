"""Live refreshes target existing systemd units, never process-name matches."""
from __future__ import annotations
import subprocess
from managed_workflows.process import checked, environment


def active(unit: str) -> bool:
    return subprocess.run(['__INSTALLER_PATH_DIR_USR__/bin/systemctl', '--user', 'is-active', '--quiet', unit],
                          env=environment(desktop=True), timeout=15, check=False).returncode == 0


def dock_stop() -> bool:
    running = active('crystal-dock.service')
    if running:
        # QSettings applications may save their old in-memory settings at exit.
        # Stop first, then write; restarting after writing can undo the profile.
        checked(['__INSTALLER_PATH_DIR_USR__/bin/systemctl', '--user', 'stop', 'crystal-dock.service'], timeout=30)
    return running


def dock_start() -> None:
    checked(['__INSTALLER_PATH_DIR_USR__/bin/systemctl', '--user', 'start', 'crystal-dock.service'], timeout=45)
    if not active('crystal-dock.service'):
        raise RuntimeError('dock restart did not become active; appearance recovery journal retained')


def refresh(components: set[str]) -> list[str]:
    warnings = []
    # Icon selection changes taskbar JSON and menu CSS. Publish first, then
    # reload the active panel once, including combined/reset-all selections.
    components = set(components)
    if 'icon' in components:
        components.add('waybar')
    # systemd knows each exact unit/main PID. A failed liveness probe after
    # commit is a refresh warning, not an assertion that file publication failed.
    actions = (
        ('waybar', 'waybar.service', ['reload', 'waybar.service']),
        ('taskview', 'waybar.service', ['reload', 'waybar.service']),
        ('waycal', 'labwc-waycal-popup.service', ['stop', 'labwc-waycal-popup.service']),
        ('mako', 'mako.service', []),
        ('theme', 'labwc-compositor.service', ['kill', '--kill-whom=main', '--signal=SIGHUP',
                                               'labwc-compositor.service']),
        ('pointer', 'labwc-compositor.service', ['kill', '--kill-whom=main', '--signal=SIGHUP',
                                                  'labwc-compositor.service']),
    )
    # A combined preset can affect several components backed by one unit.  Take
    # one state snapshot per unit for the whole refresh plan, then issue at most
    # one action for that unit.  The snapshot is operation-local and is never
    # used as an authority for a later transaction.
    states: dict[str, bool] = {}
    for component, unit, _arguments in actions:
        if component in components and unit not in states:
            try:
                states[unit] = active(unit)
            except (RuntimeError, OSError, subprocess.SubprocessError) as error:
                # Preserve the refresh warning contract when the one shared
                # liveness snapshot times out or cannot be queried.
                states[unit] = False
                warnings.append(str(error))
    for component, unit, arguments in actions:
        if component not in components:
            continue
        if component == 'taskview' and 'waybar' in components:
            continue
        if component == 'pointer' and 'theme' in components:
            continue  # Both settings use the same compositor SIGHUP.
        try:
            if states.get(unit, False):
                if component == 'mako':
                    # Mako reloads its configuration in place and retains
                    # notification history; restarting the service creates a
                    # needless visibility gap for an appearance-only change.
                    checked(['__INSTALLER_PATH_DIR_USR__/bin/systemctl', '--user', 'reload', 'mako.service'], timeout=45)
                else:
                    checked(['__INSTALLER_PATH_DIR_USR__/bin/systemctl', '--user', *arguments], timeout=45)
        except (RuntimeError, OSError, subprocess.SubprocessError) as error:
            warnings.append(str(error))
    return warnings
