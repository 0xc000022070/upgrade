import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:upgrade/design/tokens.dart';
import 'package:upgrade/design/components/arrow_stick.dart';
import 'package:upgrade/design/components/key_bar.dart';
import 'package:upgrade/design/components/key_cell.dart';
import 'package:upgrade/design/icons/upgrade_icons.dart';
import 'package:upgrade/platform/vnc/arming.dart';
import 'package:upgrade/platform/vnc/keysyms.dart';
import 'package:upgrade/features/screen/modifier_cell.dart';

/// `SUPER` is here where the terminal's bar has none: a desktop takes a compositor chord,
/// and that never comes from the IME.
const _stripModifiers = <StickyModifier>[
  StickyModifier.superKey,
  StickyModifier.ctrl,
  StickyModifier.alt,
  StickyModifier.shift,
];

const _stripKeys = <(String, int)>[
  ('ESC', Keysyms.escape),
  ('TAB', Keysyms.tab),
  ('END', Keysyms.end),
];

const _inertOpacity = 0.35;

/// A hidden [EditableText] is the only way to a soft keyboard's characters: Android
/// delivers typing as editing operations on a text field, not as key events, so each
/// typed character goes as an X keysym read off the field's value as it changes. The
/// field is mounted for as long as the route is, live or not.
class KeysLayer extends StatefulWidget {
  const KeysLayer({
    super.key,
    required this.live,
    required this.imeShown,
    required this.scrollArmed,
    required this.onScroll,
    required this.cropArmed,
    required this.onCrop,
    required this.onCharacter,
    required this.onKeysym,
  });

  final bool live;

  final bool imeShown;

  final bool scrollArmed;
  final VoidCallback onScroll;

  final bool cropArmed;
  final VoidCallback onCrop;

  final void Function(String character, Set<StickyModifier> sticky) onCharacter;
  final void Function(int keysym, Set<StickyModifier> sticky) onKeysym;

  @override
  State<KeysLayer> createState() => _KeysLayerState();
}

class _KeysLayerState extends State<KeysLayer> {
  /// A run of zero-width spaces the IME can delete into, so a backspace with nothing typed
  /// still arrives as an editing change rather than as nothing.
  static const _base = '​​​​​​​​';

  final _focus = FocusNode();
  late final TextEditingController _text = TextEditingController(text: _base);
  var _arming = const Arming();
  bool _resetting = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocusChanged);
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocusChanged);
    _focus.dispose();
    _text.dispose();
    super.dispose();
  }

  void _onFocusChanged() => setState(() {});

  bool get _keyboardUp => widget.imeShown && _focus.hasFocus;

  void _onKeyboard() {
    if (_keyboardUp) {
      _focus.unfocus();
    } else if (_focus.hasFocus) {
      SystemChannels.textInput.invokeMethod<void>('TextInput.show');
    } else {
      _focus.requestFocus();
    }
  }

  void _onChanged(String value) {
    if (_resetting) return;
    if (value.length > _base.length) {
      // By rune, not by code unit: an emoji is one keysym, and half of one is not a character
      // the host can be sent.
      for (final rune in value.substring(_base.length).runes) {
        // The field takes a multiline input type so Gboard offers ↵ where it used to offer a
        // checkmark that sent nothing. What arrives is a newline in the text, and it goes as
        // Return — a keysym, never a character, because `\n` is a C0 control with no keysym.
        if (rune == 0x0A) {
          _send(() => widget.onKeysym(Keysyms.enter, _arming.sticky));
          continue;
        }
        final character = String.fromCharCode(rune);
        _send(() => widget.onCharacter(character, _arming.sticky));
      }
    } else if (value.length < _base.length) {
      for (var i = value.length; i < _base.length; i++) {
        _send(() => widget.onKeysym(Keysyms.backSpace, _arming.sticky));
      }
    }
    // Back to the sentinel, so the field never grows and the next change is read against the
    // same baseline.
    _resetting = true;
    _text.value = const TextEditingValue(
      text: _base,
      selection: TextSelection.collapsed(offset: _base.length),
    );
    _resetting = false;
  }

  /// Every key spends the arming, the bar's and the IME's alike: the key that just went is
  /// one of the keys it was for.
  void _send(VoidCallback body) {
    body();
    final next = _arming.spent();
    if (!identical(next, _arming)) setState(() => _arming = next);
  }

  /// Offstage would take it out of the tree and the keyboard with it. Zero-sized and still
  /// focusable is what keeps the IME attached.
  Widget get _field => SizedBox(
    width: 0,
    height: 0,
    child: EditableText(
      controller: _text,
      focusNode: _focus,
      style: context.tokens.label,
      cursorColor: context.tokens.accent,
      backgroundCursorColor: context.tokens.borderSubtle,
      onChanged: _onChanged,
      // The default drops the focus, and the keyboard, when a mouse or stylus presses a key.
      onTapOutside: (_) {},
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      smartDashesType: SmartDashesType.disabled,
      smartQuotesType: SmartQuotesType.disabled,
      // `maxLines: null` is part of the same switch: [EditableText] treats a single-line
      // field's newline action as "done" and would unfocus instead of letting the character
      // through.
      keyboardType: TextInputType.multiline,
      textInputAction: TextInputAction.newline,
      maxLines: null,
    ),
  );

  @override
  Widget build(BuildContext context) {
    // The field holds its own slot whether the bar is drawn or not. Moving it reparents the
    // [EditableText], which disposes its element and takes the focus, and with the focus the
    // keyboard.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [widget.live ? _bar() : const SizedBox.shrink(), _field],
    );
  }

  Widget _bar() {
    Widget cell(
      String label,
      VoidCallback onTap, {
      UpgradeIcons? icon,
      bool armed = false,
    }) => KeyCell(
      key: ValueKey('key-$label'),
      label: label,
      icon: icon,
      armed: armed,
      minWidth: KeyBar.height,
      padding: KeyBar.cellPadding,
      onTap: onTap,
    );
    Widget held(Widget child) => IgnorePointer(
      ignoring: widget.cropArmed,
      child: Opacity(
        opacity: widget.cropArmed ? _inertOpacity : 1,
        child: child,
      ),
    );
    void key(int keysym) =>
        _send(() => widget.onKeysym(keysym, _arming.sticky));
    return KeyBar(
      keys: [
        for (final modifier in _stripModifiers)
          held(
            ModifierCell(
              key: ValueKey('key-${modifier.label}'),
              modifier: modifier,
              arming: _arming,
              onArming: (next) => setState(() => _arming = next),
            ),
          ),
        for (final (label, keysym) in _stripKeys)
          held(cell(label, () => key(keysym))),
      ],
      pinned: [
        held(
          ArrowStick(
            key: const ValueKey('key-ARROWS'),
            height: KeyBar.height,
            onArrow: (direction) => key(stickKeysyms[direction]!),
          ),
        ),
        held(
          cell(
            'SCROLL',
            widget.onScroll,
            icon: UpgradeIcons.scroll,
            armed: widget.scrollArmed,
          ),
        ),
        cell(
          'CROP',
          widget.onCrop,
          icon: UpgradeIcons.crop,
          armed: widget.cropArmed,
        ),
        held(
          cell(
            'KEYBOARD',
            _onKeyboard,
            icon: UpgradeIcons.keyboard,
            armed: _keyboardUp,
          ),
        ),
      ],
    );
  }
}
