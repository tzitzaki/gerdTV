// The channels watched last, above the buttons in the TV's player controls: Down and OK go back to the channel before,
// Right to the ones before that, without opening the list.

import 'package:material_ui/material_ui.dart';

import '../src/rust/api/library.dart';
import '../theme.dart';
import 'logo.dart';
import 'names.dart';

class RecentRow extends StatelessWidget {
  const RecentRow({
    super.key,
    required this.channels,
    required this.nowNext,
    required this.first,
    required this.onPick,
  });
  final List<ItemInfo> channels;
  final Map<String, NowNext> nowNext;

  /// The first card's focus node (the controls open on it).
  final FocusNode first;
  final ValueChanged<ItemInfo> onPick;

  static const _width = 220.0;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return SizedBox(
      // Two lines and the padding, grown with the system's text size.
      height: MediaQuery.textScalerOf(context).scale(40) + Tokens.space * 3,
      child: ListView(
        scrollDirection: Axis.horizontal,
        // The focused card's ring isn't cut off.
        clipBehavior: Clip.none,
        children: [
          for (final (i, c) in channels.indexed)
            Padding(
              padding: const EdgeInsets.only(right: Tokens.space * 1.5),
              child: SizedBox(
                width: _width,
                child: FocusRing(
                  colour: Colors.white,
                  child: Material(
                    color: Colors.white.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(Tokens.radius),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: Key('player.recent.${c.key}'),
                      focusNode: i == 0 ? first : null,
                      focusColor: Colors.transparent,
                      onTap: () => onPick(c),
                      child: Padding(
                        padding: const EdgeInsets.all(Tokens.space),
                        child: Row(
                          children: [
                            Logo.item(c, size: 40),
                            const SizedBox(width: Tokens.space),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Text(
                                    c.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: text.titleSmall?.copyWith(
                                      color: Colors.white,
                                    ),
                                  ),
                                  Text(
                                    nowNext[c.key]?.now?.title ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: text.bodySmall?.copyWith(
                                      color: Colors.white70,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
