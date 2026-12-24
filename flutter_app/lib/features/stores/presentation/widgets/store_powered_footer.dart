// The sign at the bottom of the app's store pages: whose roof this shop
// trades under. The same on the shop and on Store details.
import 'package:flutter/material.dart';

import '../../../../main.dart' show BrokaColors;

const _accent = Color(0xFFB69CFF);

class StorePoweredFooter extends StatelessWidget {
  const StorePoweredFooter({super.key});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: Colors.white.withOpacity(0.03),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white.withOpacity(0.08)),
          ),
          // A Wrap, not a Row: the whole sign fits on one line on wide
          // phones, and folds onto two on narrow ones instead of
          // overflowing.
          child: const Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                Icon(Icons.storefront_outlined, color: _accent, size: 18),
                Text('Powered by BROKA',
                    style: TextStyle(color: BrokaColors.textMid, fontSize: 12.5,
                        fontWeight: FontWeight.w600)),
                SizedBox(
                    height: 14,
                    child: VerticalDivider(
                        color: BrokaColors.textMid, thickness: 1, width: 1)),
                Text('Intelligent Commerce',
                    style: TextStyle(color: BrokaColors.textMid, fontSize: 12.5,
                        fontStyle: FontStyle.italic)),
              ]),
        ),
      );
}
