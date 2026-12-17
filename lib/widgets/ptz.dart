/*
 * This file is a part of Bluecherry Client (https://github.com/bluecherrydvr/unity).
 *
 * Copyright 2022 Bluecherry, LLC
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License as
 * published by the Free Software Foundation; either version 3 of
 * the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <http://www.gnu.org/licenses/>.
 */

import 'package:bluecherry_client/api/api.dart';
import 'package:bluecherry_client/l10n/generated/app_localizations.dart';
import 'package:bluecherry_client/models/device.dart';
import 'package:bluecherry_client/widgets/hover_button.dart';
import 'package:bluecherry_client/widgets/squared_icon_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

typedef PTZComamndsBuilder =
    Widget Function(
      BuildContext context,
      List<PTZControllerCommand> commands,
      BoxConstraints constraints,
    );

class PTZControllerCommand {
  final Movement movement;
  final PTZCommand command;

  const PTZControllerCommand({
    this.movement = Movement.noMovement,
    this.command = PTZCommand.move,
  });
}

class PTZController extends StatefulWidget {
  const PTZController({
    super.key,
    required this.builder,
    required this.device,
    this.enabled = true,
    this.onExit,
    this.showPanel = true,
  });

  final PTZComamndsBuilder builder;
  final Device device;

  final bool enabled;

  /// Called when the user asks to leave PTZ mode (Esc key or the close button
  /// of the on-screen panel).
  final VoidCallback? onExit;

  /// Whether to show the on-screen PTZ panel (arrows + zoom) while PTZ is
  /// enabled.
  final bool showPanel;

  @override
  State<PTZController> createState() => _PTZControllerState();

  static PTZController of(BuildContext context) {
    return context.findAncestorWidgetOfExactType<PTZController>()!;
  }
}

class _PTZControllerState extends State<PTZController> {
  /// This ensures the commands will be sent only once.
  bool lock = false;

  List<PTZControllerCommand> commands = [];

  final FocusNode _focusNode = FocusNode(debugLabel: 'PTZController');

  /// Keyboard keys currently held down that control the PTZ.
  final Set<LogicalKeyboardKey> _pressedKeys = {};

  /// Direction currently requested by the on-screen panel, if any.
  _PtzVector? _panelVector;

  /// The last vector sent to the server. Used to avoid sending the same
  /// command twice and to know when a "stop" is needed.
  _PtzVector _lastSent = const _PtzVector();

  /// Commands are sent one after the other. The server can take a moment to
  /// talk to the camera (ONVIF), so a "stop" sent right after a "move" could
  /// otherwise reach the camera first, leaving it moving forever.
  Future<void> _queue = Future.value();

  void _enqueue(Future<void> Function() task) {
    _queue = _queue.then((_) => task()).catchError((Object error) {
      debugPrint('PTZ command failed: $error');
    });
  }

  static final _upKeys = {LogicalKeyboardKey.arrowUp};
  static final _downKeys = {LogicalKeyboardKey.arrowDown};
  static final _leftKeys = {LogicalKeyboardKey.arrowLeft};
  static final _rightKeys = {LogicalKeyboardKey.arrowRight};
  static final _zoomInKeys = {
    LogicalKeyboardKey.add,
    LogicalKeyboardKey.equal,
    LogicalKeyboardKey.numpadAdd,
    LogicalKeyboardKey.pageUp,
  };
  static final _zoomOutKeys = {
    LogicalKeyboardKey.minus,
    LogicalKeyboardKey.numpadSubtract,
    LogicalKeyboardKey.pageDown,
  };

  static final _allKeys = {
    ..._upKeys,
    ..._downKeys,
    ..._leftKeys,
    ..._rightKeys,
    ..._zoomInKeys,
    ..._zoomOutKeys,
  };

  @override
  void initState() {
    super.initState();
    if (widget.enabled) _requestFocusSoon();
  }

  @override
  void didUpdateWidget(covariant PTZController oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.enabled && !oldWidget.enabled) {
      _requestFocusSoon();
    } else if (!widget.enabled && oldWidget.enabled) {
      _pressedKeys.clear();
      _panelVector = null;
      _sync();
    }
  }

  @override
  void dispose() {
    if (!_lastSent.isIdle) {
      final device = widget.device;
      _enqueue(
        () => API.instance.ptz(
          device: device,
          movement: Movement.noMovement,
          command: PTZCommand.stop,
        ),
      );
    }
    _focusNode.dispose();
    super.dispose();
  }

  void _requestFocusSoon() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.enabled) _focusNode.requestFocus();
    });
  }

  /// Builds the direction requested by the keyboard.
  _PtzVector get _keyboardVector {
    bool any(Set<LogicalKeyboardKey> keys) =>
        _pressedKeys.any((k) => keys.contains(k));

    final up = any(_upKeys), down = any(_downKeys);
    final left = any(_leftKeys), right = any(_rightKeys);
    final zIn = any(_zoomInKeys), zOut = any(_zoomOutKeys);

    return _PtzVector(
      tilt: up == down ? null : (up ? 'u' : 'd'),
      pan: left == right ? null : (left ? 'l' : 'r'),
      zoom: zIn == zOut ? null : (zIn ? 't' : 'w'),
    );
  }

  /// Sends to the server whatever is needed to match the current input.
  void _sync() {
    final target = _panelVector ?? _keyboardVector;
    if (target == _lastSent) return;

    final previous = _lastSent;
    _lastSent = target;

    if (target.isIdle) {
      if (previous.isIdle) return;
      _enqueue(_sendStop);
      return;
    }

    _enqueue(() => _sendMove(target));
  }

  Future<void> _sendStop() async {
    const cmd = PTZControllerCommand(command: PTZCommand.stop);
    if (mounted) setState(() => commands.add(cmd));
    await API.instance.ptz(
      device: widget.device,
      movement: Movement.noMovement,
      command: PTZCommand.stop,
    );
    if (mounted) setState(() => commands.remove(cmd));
  }

  Future<void> _sendMove(_PtzVector target) async {
    final cmd = PTZControllerCommand(movement: target.asMovement);
    if (mounted) setState(() => commands.add(cmd));
    await API.instance.ptzMove(
      device: widget.device,
      pan: target.pan,
      tilt: target.tilt,
      zoom: target.zoom,
      // 0 = keep moving until a "stop" is sent (when the key or button is
      // released). Any positive value makes the server stop by itself after
      // that many milliseconds.
      duration: 0,
    );
    if (mounted) setState(() => commands.remove(cmd));
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (!widget.enabled) return KeyEventResult.ignored;
    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent) widget.onExit?.call();
      return KeyEventResult.handled;
    }

    if (!_allKeys.contains(key)) return KeyEventResult.ignored;

    if (event is KeyDownEvent) {
      _pressedKeys.add(key);
      _sync();
    } else if (event is KeyUpEvent) {
      _pressedKeys.remove(key);
      _sync();
    }
    // Key repeats are ignored: the camera keeps moving until the key is
    // released.
    return KeyEventResult.handled;
  }

  void _onPanelPress(_PtzVector vector) {
    _focusNode.requestFocus();
    _panelVector = vector;
    _sync();
  }

  void _onPanelRelease() {
    _panelVector = null;
    _sync();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) {
      return HoverButton(
        forceEnabled: true,
        hitTestBehavior: HitTestBehavior.deferToChild,
        listenTo: const {ButtonStates.hovering},
        builder:
            (context, _) => LayoutBuilder(
              builder: (context, constraints) {
                return widget.builder(context, commands, constraints);
              },
            ),
      );
    }

    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: _onKeyEvent,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => _focusNode.requestFocus(),
        child: HoverButton(
          onPressed: () {},
          onTapUp: () {
            debugPrint('stopping');
            _lastSent = const _PtzVector();
            _enqueue(_sendStop);
          },
          onVerticalDragUpdate: (d) async {
            if (lock) return;
            lock = true;

            if (d.delta.dy < 0) {
              debugPrint('moving up ${d.delta.dy}');

              const cmd = PTZControllerCommand(movement: Movement.moveNorth);
              setState(() => commands.add(cmd));
              _lastSent = _PtzVector.dragging;
              _enqueue(
                () => API.instance.ptz(
                  device: widget.device,
                  movement: Movement.moveNorth,
                ),
              );
              if (mounted) setState(() => commands.remove(cmd));
            } else {
              debugPrint('moving down ${d.delta.dy}');
              const cmd = PTZControllerCommand(movement: Movement.moveSouth);
              setState(() => commands.add(cmd));
              _lastSent = _PtzVector.dragging;
              _enqueue(
                () => API.instance.ptz(
                  device: widget.device,
                  movement: Movement.moveSouth,
                ),
              );
              if (mounted) setState(() => commands.remove(cmd));
            }
          },
          onVerticalDragEnd: (_) => lock = false,
          onHorizontalDragUpdate: (d) async {
            if (lock) return;
            lock = true;

            if (d.delta.dx < 0) {
              debugPrint('moving left ${d.delta.dx}');
              const cmd = PTZControllerCommand(movement: Movement.moveWest);
              setState(() => commands.add(cmd));
              _lastSent = _PtzVector.dragging;
              _enqueue(
                () => API.instance.ptz(
                  device: widget.device,
                  movement: Movement.moveWest,
                ),
              );
              if (mounted) setState(() => commands.remove(cmd));
            } else {
              debugPrint('moving right ${d.delta.dx}');
              const cmd = PTZControllerCommand(movement: Movement.moveEast);
              setState(() => commands.add(cmd));
              _lastSent = _PtzVector.dragging;
              _enqueue(
                () => API.instance.ptz(
                  device: widget.device,
                  movement: Movement.moveEast,
                ),
              );
              if (mounted) setState(() => commands.remove(cmd));
            }
          },
          onHorizontalDragEnd: (_) => lock = false,
          onScaleUpdate: (details) async {
            if (lock ||
                details.scale.isNegative ||
                details.scale.toString().runes.last.isEven) {
              return;
            }
            lock = true;

            if (details.scale > 1.0) {
              debugPrint('zooming up');
              const cmd = PTZControllerCommand(movement: Movement.moveTele);
              setState(() => commands.add(cmd));
              _lastSent = _PtzVector.dragging;
              _enqueue(
                () => API.instance.ptz(
                  device: widget.device,
                  movement: Movement.moveTele,
                ),
              );
              if (mounted) setState(() => commands.remove(cmd));
            } else {
              debugPrint('zooming down');
              const cmd = PTZControllerCommand(movement: Movement.moveWide);
              setState(() => commands.add(cmd));
              _lastSent = _PtzVector.dragging;
              _enqueue(
                () => API.instance.ptz(
                  device: widget.device,
                  movement: Movement.moveWide,
                ),
              );
              if (mounted) setState(() => commands.remove(cmd));
            }
          },
          onScaleEnd: (_) => lock = false,
          builder: (context, states) {
            return Stack(
              children: [
                Positioned.fill(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      return widget.builder(context, commands, constraints);
                    },
                  ),
                ),
                if (widget.showPanel)
                  Positioned.fill(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        // On small tiles the panel would cover the whole
                        // video; the keyboard still works there.
                        if (constraints.maxHeight < 230 ||
                            constraints.maxWidth < 220) {
                          return const SizedBox.shrink();
                        }
                        return Stack(
                          children: [
                            PositionedDirectional(
                              start: 12.0,
                              bottom: 48.0,
                              child: _PTZPanel(
                                onPress: _onPanelPress,
                                onRelease: _onPanelRelease,
                                onClose: widget.onExit,
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// A PTZ direction: any combination of pan, tilt and zoom.
@immutable
class _PtzVector {
  /// `'l'` or `'r'`
  final String? pan;

  /// `'u'` or `'d'`
  final String? tilt;

  /// `'t'` or `'w'`
  final String? zoom;

  const _PtzVector({this.pan, this.tilt, this.zoom});

  /// Marks that the camera is moving because of a mouse/touch drag, so the
  /// next keyboard or panel release knows a "stop" is needed.
  static const dragging = _PtzVector(zoom: 'drag');

  bool get isIdle => pan == null && tilt == null && zoom == null;

  /// A [Movement] that approximates this vector, used only to display the
  /// command being sent.
  Movement get asMovement {
    if (tilt == 'u') return Movement.moveNorth;
    if (tilt == 'd') return Movement.moveSouth;
    if (pan == 'l') return Movement.moveWest;
    if (pan == 'r') return Movement.moveEast;
    if (zoom == 't') return Movement.moveTele;
    if (zoom == 'w') return Movement.moveWide;
    return Movement.noMovement;
  }

  @override
  bool operator ==(Object other) =>
      other is _PtzVector &&
      other.pan == pan &&
      other.tilt == tilt &&
      other.zoom == zoom;

  @override
  int get hashCode => Object.hash(pan, tilt, zoom);
}

/// On-screen PTZ controls: 8 direction arrows, zoom in/out and a close button.
///
/// The camera moves while a button is held down and stops when it is
/// released.
class _PTZPanel extends StatelessWidget {
  const _PTZPanel({
    super.key,
    required this.onPress,
    required this.onRelease,
    this.onClose,
  });

  final ValueChanged<_PtzVector> onPress;
  final VoidCallback onRelease;
  final VoidCallback? onClose;

  static const double _buttonSize = 34.0;

  Widget _button(IconData icon, _PtzVector vector, String tooltip) {
    return _PTZHoldButton(
      icon: icon,
      tooltip: tooltip,
      size: _buttonSize,
      onPress: () => onPress(vector),
      onRelease: onRelease,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: Colors.black.withValues(alpha: 0.55),
      borderRadius: BorderRadius.circular(10.0),
      child: Padding(
        padding: const EdgeInsets.all(6.0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _button(Icons.north_west,
                            const _PtzVector(pan: 'l', tilt: 'u'), 'Arriba-izquierda'),
                        _button(Icons.keyboard_arrow_up,
                            const _PtzVector(tilt: 'u'), 'Arriba (↑)'),
                        _button(Icons.north_east,
                            const _PtzVector(pan: 'r', tilt: 'u'), 'Arriba-derecha'),
                      ],
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _button(Icons.keyboard_arrow_left,
                            const _PtzVector(pan: 'l'), 'Izquierda (←)'),
                        SizedBox(
                          width: _buttonSize,
                          height: _buttonSize,
                          child: Icon(
                            Icons.videogame_asset,
                            size: 18.0,
                            color: theme.colorScheme.primary,
                          ),
                        ),
                        _button(Icons.keyboard_arrow_right,
                            const _PtzVector(pan: 'r'), 'Derecha (→)'),
                      ],
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _button(Icons.south_west,
                            const _PtzVector(pan: 'l', tilt: 'd'), 'Abajo-izquierda'),
                        _button(Icons.keyboard_arrow_down,
                            const _PtzVector(tilt: 'd'), 'Abajo (↓)'),
                        _button(Icons.south_east,
                            const _PtzVector(pan: 'r', tilt: 'd'), 'Abajo-derecha'),
                      ],
                    ),
                  ],
                ),
                const SizedBox(width: 6.0),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _button(Icons.zoom_in, const _PtzVector(zoom: 't'),
                        'Acercar (+ / Re Pág)'),
                    _button(Icons.zoom_out, const _PtzVector(zoom: 'w'),
                        'Alejar (− / Av Pág)'),
                    if (onClose != null)
                      SizedBox(
                        width: _buttonSize,
                        height: _buttonSize,
                        child: IconButton(
                          padding: EdgeInsets.zero,
                          iconSize: 18.0,
                          tooltip: 'Salir del PTZ (Esc)',
                          icon: const Icon(Icons.close, color: Colors.white),
                          onPressed: onClose,
                        ),
                      ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 4.0),
            const Text(
              'Flechas: mover · +/−: zoom · Esc: salir',
              style: TextStyle(color: Colors.white70, fontSize: 10.0),
            ),
          ],
        ),
      ),
    );
  }
}

/// A button that calls [onPress] when pressed and [onRelease] when released
/// (or when the pointer is cancelled).
class _PTZHoldButton extends StatefulWidget {
  const _PTZHoldButton({
    required this.icon,
    required this.tooltip,
    required this.size,
    required this.onPress,
    required this.onRelease,
  });

  final IconData icon;
  final String tooltip;
  final double size;
  final VoidCallback onPress;
  final VoidCallback onRelease;

  @override
  State<_PTZHoldButton> createState() => _PTZHoldButtonState();
}

class _PTZHoldButtonState extends State<_PTZHoldButton> {
  bool _pressed = false;

  void _down() {
    if (_pressed) return;
    setState(() => _pressed = true);
    widget.onPress();
  }

  void _up() {
    if (!_pressed) return;
    setState(() => _pressed = false);
    widget.onRelease();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 600),
      child: Listener(
        onPointerDown: (_) => _down(),
        onPointerUp: (_) => _up(),
        onPointerCancel: (_) => _up(),
        // Claims taps and drags so the video tile underneath does not react
        // (the tile also listens for drags to move the camera).
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {},
          onPanStart: (_) {},
          onPanUpdate: (_) {},
          onPanEnd: (_) {},
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            width: widget.size,
            height: widget.size,
            margin: const EdgeInsets.all(1.0),
            decoration: BoxDecoration(
              color:
                  _pressed
                      ? theme.colorScheme.primary.withValues(alpha: 0.85)
                      : Colors.white.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6.0),
            ),
            child: Icon(widget.icon, color: Colors.white, size: 20.0),
          ),
        ),
      ),
    );
  }
}

/// This widget is used to display the PTZ commands sent to the server.
///
/// When the server receives the command, the command vanishes.
class PTZData extends StatelessWidget {
  final List<PTZControllerCommand> commands;

  const PTZData({super.key, required this.commands});

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: AlignmentDirectional.centerEnd,
      child: Container(
        margin: const EdgeInsetsDirectional.only(end: 16.0),
        constraints: const BoxConstraints(minHeight: 140.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children:
              commands
                  .map<String>((cmd) {
                    switch (cmd.command) {
                      case PTZCommand.move:
                        return '${cmd.command.locale(context)}: ${cmd.movement.locale(context)}';
                      case PTZCommand.stop:
                        return cmd.command.locale(context);
                    }
                  })
                  .map<Widget>((text) {
                    return Text(
                      text,
                      style: const TextStyle(color: Colors.white),
                    );
                  })
                  .toList(),
        ),
      ),
    );
  }
}

/// A button that toggles PTZ on/off.
class PTZToggleButton extends StatelessWidget {
  final bool ptzEnabled;
  final ValueChanged<bool> onChanged;

  final Color? enabledColor;
  final Color? disabledColor;

  const PTZToggleButton({
    super.key,
    required this.ptzEnabled,
    required this.onChanged,
    this.enabledColor,
    this.disabledColor,
  });

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return Row(
      children: [
        SquaredIconButton(
          icon: Icon(
            Icons.videogame_asset,
            color:
                ptzEnabled
                    ? enabledColor ?? Colors.white
                    : disabledColor ??
                        theme.colorScheme.onSurface.withValues(alpha: 0.86),
          ),
          tooltip: ptzEnabled ? loc.enabledPTZ : loc.disabledPTZ,
          onPressed: () => onChanged(!ptzEnabled),
        ),
        // TODO(bdlukaa): Enable presets when the API is ready
        // SquaredIconButton(
        //   icon: Icon(
        //     Icons.dataset,
        //     color: ptzEnabled ? Colors.white : theme.disabledColor,
        //   ),
        //   tooltip: ptzEnabled
        //       ? loc.enabledPTZ
        //       : loc.disabledPTZ,
        //   onPressed: !ptzEnabled
        //       ? null
        //       : () {
        //           showDialog(
        //             context: context,
        //             builder: (context) {
        //               return PresetsDialog(device: widget.device);
        //             },
        //           );
        //         },
        // ),
      ],
    );
  }
}
