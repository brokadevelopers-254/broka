part of 'my_store_screen.dart';

// ── Settings ─────────────────────────────────────────────────────────────────
//
// Every part of the store, grouped the way a phone's own settings are:
// a profile at the top (the store as buyers meet it, and how complete it
// is), then orders, the business, how buyers see it (with the pictures
// themselves), where to find it, and - set apart - deleting it. Each row
// opens the setup wizard's own page for it; the link is shown but fixed.

class _SettingsTab extends StatefulWidget {
  const _SettingsTab({
    required this.store,
    required this.repo,
    required this.onStoreChanged,
    required this.onDeleted,
  });

  final Store store;
  final StoresRepository repo;
  final ValueChanged<Store> onStoreChanged;

  /// Called once the store is gone, so My Store can show its empty state
  /// instead of a dashboard for a store that no longer exists.
  final Future<void> Function() onDeleted;

  @override
  State<_SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<_SettingsTab> {
  Store get store => widget.store;

  bool _deleting = false;
  bool _savingOrders = false;

  /// The owner's own switch for new order requests. Pausing asks what
  /// buyers should be told; orders already sent carry on either way.
  Future<void> _setAccepting(BuildContext context, bool on) async {
    String? note;
    if (!on) {
      note = await askPauseOrdersNote(context);
      if (note == null || !context.mounted) return;
    }
    setState(() => _savingOrders = true);
    final result = await widget.repo.setAcceptingOrders(store.id, on, note: note);
    if (!context.mounted) return;
    setState(() => _savingOrders = false);
    switch (result) {
      case Success(:final data):
        widget.onStoreChanged(data);
      case Failure(:final message):
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _edit(BuildContext context, StoreSetupStep step) =>
      _editStore(context, store, step, widget.onStoreChanged);

  /// Deleting a store is not a switch that can be flipped back: the link
  /// dies and every product is archived. So it asks first, and the button
  /// in the dialog says exactly what happens.
  Future<void> _confirmDelete(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: BrokaColors.bgMid,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(CcRadius.lg)),
        title: const Text('Delete this store?',
            style: TextStyle(color: BrokaColors.textHigh)),
        content: Text(
            '${store.name} will disappear for buyers and its link '
            '${store.displayUrl} will stop working. Its '
            '${store.listingCount} product${store.listingCount == 1 ? '' : 's'} '
            'will be archived - no longer for sale anywhere on BROKA. '
            'This cannot be undone.',
            style: const TextStyle(color: BrokaColors.textMid, height: 1.45)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
          TextButton(
            key: const Key('confirm-delete-store'),
            onPressed: () => Navigator.pop(d, true),
            child: const Text('Delete store',
                style: TextStyle(color: BrokaColors.danger, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;

    setState(() => _deleting = true);
    final result = await widget.repo.deleteStore(store.id);
    if (!context.mounted) return;
    switch (result) {
      case Success(:final data):
        // The dashboard re-reads /stores/mine and lands on "no store yet".
        await widget.onDeleted();
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(data > 0
              ? 'Store deleted. $data product${data == 1 ? '' : 's'} archived.'
              : 'Store deleted.'),
        ));
      case Failure(:final message):
        setState(() => _deleting = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  /// What is left to set up, for the profile's ring and Zeno.
  List<({String title, StoreSetupStep step})> get _missing => [
        if (store.logoSource == null) (title: 'Add your logo', step: StoreSetupStep.logo),
        if (!store.isVirtual && store.photoImages.isEmpty && store.photos.isEmpty)
          (title: 'Add photos of your shop', step: StoreSetupStep.photos),
        if ((store.description ?? '').trim().isEmpty)
          (title: 'Say what you sell', step: StoreSetupStep.category),
        if (store.businessEmail == null || !store.businessEmailVerified)
          (title: store.businessEmail == null ? 'Add a business email' : 'Verify your business email',
              step: StoreSetupStep.email),
        if (!store.isVirtual && !store.liveOpenStatus.isKnown)
          (title: 'Add your opening hours', step: StoreSetupStep.hours),
        if (store.deliveryCoverageLabel == null)
          (title: 'Say where you deliver', step: StoreSetupStep.coverage),
      ];

  StoreZenoBrief _zenoBrief() {
    final missing = _missing;
    return StoreZenoBrief(
      destination: StoreDestination.settings,
      headline: missing.isEmpty
          ? 'Everything buyers look for is filled in.'
          : '${missing.length} thing${missing.length == 1 ? '' : 's'} buyers look for '
              '${missing.length == 1 ? 'is' : 'are'} missing from your store.',
      notes: [
        for (final m in missing)
          StoreZenoNote(
            id: 'setup-${m.step.name}',
            title: m.title,
            tone: CcTone.warning,
            icon: Icons.edit_note_rounded,
            actionLabel: 'Fix',
            onAction: () => _edit(context, m.step),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final photoCount = store.photoImages.isNotEmpty ? store.photoImages.length : store.photos.length;
    final status = store.liveOpenStatus;
    final pauseNote = (store.ordersPauseNote ?? '').trim();
    final brief = _zenoBrief();
    return StoreZenoPublisher(
      brief: brief,
      child: _DestinationList(key: const Key('settings-list'), children: [
        _StoreProfileCard(
          store: store,
          missing: _missing.length,
          onOpenZeno: () => showStoreZenoPanel(context, brief: brief,
              onAskMarketing: () => _openDestination(context, StoreDestination.marketing)),
        ),
        const SizedBox(height: CcSpace.section),
        if (store.ordersEnabled) ...[
          CcGroup(title: 'Orders', children: [
            SwitchListTile(
              key: const Key('accepting-orders-switch'),
              value: store.acceptingOrders,
              activeColor: CcColors.success,
              onChanged: _savingOrders ? null : (on) => _setAccepting(context, on),
              contentPadding: const EdgeInsets.fromLTRB(14, 6, 10, 6),
              secondary: CcIconBadge(
                icon: Icons.receipt_long_rounded,
                tone: store.acceptingOrders ? CcTone.success : CcTone.warning,
                size: 34,
              ),
              title: const Text('Taking new orders', style: CcText.bodyStrong),
              subtitle: Text(
                  store.acceptingOrders
                      ? 'Buyers can send you order requests from your store page.'
                      : pauseNote.isEmpty
                          ? 'Paused. Buyers can browse but not order.'
                          : 'Paused. Buyers see: "$pauseNote"',
                  style: CcText.caption.copyWith(color: CcColors.inkSoft)),
            ),
          ]),
          const SizedBox(height: CcSpace.x6),
        ],
        CcGroup(title: 'Your business', children: [
          CcListRow(
            icon: Icons.storefront_outlined,
            title: 'Store type',
            value: store.storeType.label,
            detail: store.storeType.description,
            onTap: () => _edit(context, StoreSetupStep.type),
          ),
          if (!store.isVirtual)
            CcListRow(
              icon: Icons.schedule_rounded,
              tone: status.isOpen ? CcTone.success : CcTone.brand,
              title: 'Opening hours',
              value: status.isKnown ? status.label : 'Not provided - buyers see "unavailable"',
              valueMissing: !status.isKnown,
              onTap: () => _edit(context, StoreSetupStep.hours),
            ),
          CcListRow(
            icon: Icons.local_shipping_outlined,
            title: 'Delivery and service area',
            value: [
              store.deliveryCoverageLabel ?? 'Not set',
              if ((store.deliveryNote ?? '').trim().isNotEmpty) store.deliveryNote!.trim(),
            ].join(' · '),
            valueMissing: store.deliveryCoverageLabel == null,
            onTap: () => _edit(context, StoreSetupStep.coverage),
          ),
        ]),
        const SizedBox(height: CcSpace.x6),
        CcGroup(title: 'How buyers see it', children: [
          CcListRow(
            icon: Icons.badge_outlined,
            title: 'Store name',
            value: store.name,
            onTap: () => _edit(context, StoreSetupStep.name),
          ),
          CcListRow(
            icon: Icons.category_outlined,
            title: 'Categories and description',
            value: [
              store.categories.isEmpty ? 'Not set' : store.categories.join(', '),
              if ((store.description ?? '').isNotEmpty) store.description!,
            ].join(' · '),
            onTap: () => _edit(context, StoreSetupStep.category),
          ),
          _PicturesRow(store: store, onEdit: (step) => _edit(context, step)),
          if (!store.isVirtual)
            CcListRow(
              icon: Icons.photo_library_outlined,
              title: 'Photos of the shop',
              value: '${store.cover != null ? 'Cover photo' : 'No cover'}, '
                  '$photoCount shop photo${photoCount == 1 ? '' : 's'}',
              onTap: () => _edit(context, StoreSetupStep.photos),
            ),
        ]),
        const SizedBox(height: CcSpace.x6),
        CcGroup(title: 'Where to find you', children: [
          if (!store.isVirtual)
            CcListRow(
              icon: Icons.place_outlined,
              title: 'Location',
              value: [store.locationDescription, store.subcounty, store.county]
                  .where((s) => s != null && s.trim().isNotEmpty).join(', ').ifEmpty('Not set'),
              onTap: () => _edit(context, StoreSetupStep.location),
            )
          else
            const CcListRow(
              icon: Icons.language_rounded,
              tone: CcTone.info,
              title: 'Online store',
              value: 'No shop address or map pin - buyers see where you deliver instead.',
            ),
          CcListRow(
            icon: Icons.alternate_email_rounded,
            title: 'Business email',
            value: store.businessEmail == null
                ? 'None'
                : '${store.businessEmail}${store.businessEmailVerified ? '' : ' (not verified)'}',
            valueMissing: store.businessEmail == null,
            onTap: () => _edit(context, StoreSetupStep.email),
            trailing: store.businessEmailVerified
                ? const Row(mainAxisSize: MainAxisSize.min, children: [
                    Tooltip(
                      message: 'Verified',
                      child: Icon(Icons.verified_rounded, color: CcColors.successInk, size: 20),
                    ),
                    SizedBox(width: 2),
                    Icon(Icons.chevron_right_rounded, color: CcColors.inkMuted),
                  ])
                : null,
          ),
          CcListRow(
            icon: Icons.phone_outlined,
            title: 'Public store phone',
            value: store.publicPhone ?? 'Hidden - not shown to buyers',
            valueMissing: store.publicPhone == null,
            onTap: () => _edit(context, StoreSetupStep.email),
          ),
          CcListRow(
            icon: Icons.chat_bubble_outline_rounded,
            title: 'WhatsApp number',
            value: store.whatsappPhone ?? 'Hidden - no WhatsApp button',
            valueMissing: store.whatsappPhone == null,
            onTap: () => _edit(context, StoreSetupStep.email),
          ),
        ]),
        const SizedBox(height: CcSpace.x6),
        const CcEyebrow('Your selling'),
        const SellerDashboardLink(),
        const SizedBox(height: CcSpace.x6),
        const CcEyebrow('Deleting your store'),
        CcPanel(
          key: const Key('delete-store'),
          tone: CcTone.danger,
          toneStrength: 0.7,
          padding: const EdgeInsets.fromLTRB(14, 14, 10, 14),
          onTap: _deleting ? null : () => _confirmDelete(context),
          child: Row(children: [
            const CcIconBadge(icon: Icons.delete_forever_outlined, tone: CcTone.danger, size: 38),
            const SizedBox(width: 12),
            const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Delete this store',
                  style: TextStyle(color: CcColors.dangerInk, fontSize: 14.5, fontWeight: FontWeight.w700)),
              SizedBox(height: 2),
              Text('Closes the shop and its link for good, and archives its products. '
                  'You can open a new store afterwards.',
                  style: CcText.caption),
            ])),
            _deleting
                ? const SizedBox(
                    width: 20, height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2.2, color: CcColors.danger))
                : const Icon(Icons.chevron_right_rounded, color: CcColors.dangerInk),
          ]),
        ),
      ]),
    );
  }
}

/// The store as buyers meet it, at the top of Settings: its logo, name and
/// link, and how much of what buyers look for is filled in.
class _StoreProfileCard extends StatelessWidget {
  const _StoreProfileCard({required this.store, required this.missing, required this.onOpenZeno});
  final Store store;
  final int missing;
  final VoidCallback onOpenZeno;

  @override
  Widget build(BuildContext context) {
    // Six things buyers look for (_SettingsTabState._missing); fewer apply
    // to an online store, which has no shop photos or hours.
    final total = store.isVirtual ? 4 : 6;
    final done = (total - missing).clamp(0, total);
    return CcPanel(
      key: const Key('settings-profile'),
      // The panel that leads Settings, lit violet like the Overview's hero
      // (it was the category's colour: cyan for Electronics).
      glow: true,
      radius: CcRadius.xl,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          StoreLogo(store: store, size: 56),
          const SizedBox(width: 14),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(store.name, maxLines: 2, overflow: TextOverflow.ellipsis, style: CcText.title),
            const SizedBox(height: 6),
            // The link is the store's identity, and it is fixed: said
            // here, once, with the lock, rather than as a row that looks
            // editable.
            const Text('Store link', style: CcText.micro),
            const SizedBox(height: 2),
            Row(children: [
              Flexible(
                child: Text(store.displayUrl, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: CcColors.violetInk, fontSize: 12.5, fontWeight: FontWeight.w700)),
              ),
              const SizedBox(width: 5),
              const Tooltip(
                message: "A store's link can't change",
                child: Icon(Icons.lock_outline_rounded, color: CcColors.inkMuted, size: 15),
              ),
            ]),
          ])),
          CcRing(
            value: done / total,
            size: 56,
            stroke: 5,
            colors: missing == 0 ? const [CcColors.success, CcColors.cyan] : const [CcColors.violet, CcColors.cyan],
            child: Text('$done/$total', style: CcText.figures(const TextStyle(
                color: CcColors.ink, fontSize: 12.5, fontWeight: FontWeight.w800))),
          ),
        ]),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(
            child: Text(
              missing == 0
                  ? 'Everything buyers look for is filled in.'
                  : '$missing thing${missing == 1 ? '' : 's'} buyers look for '
                      '${missing == 1 ? 'is' : 'are'} not filled in yet.',
              style: CcText.body.copyWith(fontSize: 13),
            ),
          ),
          if (missing > 0) ...[
            const SizedBox(width: 8),
            CcButton(
              key: const Key('settings-ask-zeno'),
              label: 'Show me',
              icon: Icons.auto_awesome_rounded,
              kind: CcButtonKind.tonal,
              compact: true,
              onPressed: onOpenZeno,
            ),
          ],
        ]),
      ]),
    );
  }
}

/// The logo and the shop's photos as buyers see them, each a tap from the
/// page that changes it. A seller who thinks a picture isn't drawing
/// buyers needs it to be visible, not buried behind a row of text.
class _PicturesRow extends StatelessWidget {
  const _PicturesRow({required this.store, required this.onEdit});

  final Store store;
  final ValueChanged<StoreSetupStep> onEdit;

  @override
  Widget build(BuildContext context) {
    // The strip shows stored (asset) photos only. A store created before
    // images were assets carries bare base64 in `photos`, which the media
    // backfill converts; those are shown on the edit page instead, so a
    // raw `photos` string is never painted on this screen.
    final shop = [for (final p in store.photoImages) p.medium];
    final legacyCount = store.photoImages.isEmpty ? store.photos.length : 0;
    // A virtual store has no shopfront to photograph. Its logo is the whole
    // visual identity; asking for "photos of your shop" would be a task it
    // can never complete honestly.
    final needsShopPhotos = !store.isVirtual;
    return Padding(
      key: const Key('settings-pictures'),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(needsShopPhotos ? 'Logo and pictures' : 'Logo',
              style: CcText.caption.copyWith(color: CcColors.inkMuted))),
          TextButton(
            key: Key(needsShopPhotos ? 'edit-photos' : 'edit-logo-button'),
            onPressed: () => onEdit(needsShopPhotos ? StoreSetupStep.photos : StoreSetupStep.logo),
            style: TextButton.styleFrom(minimumSize: const Size(0, 40)),
            child: Text(needsShopPhotos ? 'Change photos' : 'Change logo',
                style: const TextStyle(color: CcColors.violetInk, fontWeight: FontWeight.w700, fontSize: 12.5)),
          ),
        ]),
        Row(children: [
          Semantics(
            button: true,
            label: 'Change your logo',
            child: GestureDetector(
              key: const Key('edit-logo'),
              onTap: () => onEdit(StoreSetupStep.logo),
              child: Stack(children: [
                StoreLogo(store: store, size: 58),
                Positioned(
                  right: 0, bottom: 0,
                  child: Container(
                    padding: const EdgeInsets.all(3),
                    decoration: const BoxDecoration(color: CcColors.canvas, shape: BoxShape.circle),
                    child: const Icon(Icons.edit_rounded, size: 11, color: CcColors.violetInk),
                  ),
                ),
              ]),
            ),
          ),
          if (needsShopPhotos) ...[
            const SizedBox(width: 12),
            Expanded(
              child: shop.isEmpty
                  ? TextButton.icon(
                      key: const Key('add-shop-photos'),
                      onPressed: () => onEdit(StoreSetupStep.photos),
                      icon: Icon(legacyCount > 0 ? Icons.photo_library_outlined : Icons.add_a_photo_outlined,
                          size: 16, color: CcColors.violetInk),
                      label: Text(
                          legacyCount > 0
                              ? '$legacyCount shop photo${legacyCount == 1 ? '' : 's'} - change them'
                              : 'Add photos of your shop',
                          style: const TextStyle(color: CcColors.violetInk, fontSize: 12.5)),
                    )
                  : SizedBox(
                      height: 58,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: shop.length,
                        separatorBuilder: (_, __) => const SizedBox(width: 8),
                        itemBuilder: (_, i) => GestureDetector(
                          key: Key('shop-photo-$i'),
                          onTap: () => onEdit(StoreSetupStep.photos),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(12),
                            child: SizedBox(width: 78, height: 58, child: BrokaImage(shop[i], fit: BoxFit.cover)),
                          ),
                        ),
                      ),
                    ),
            ),
          ],
        ]),
        const SizedBox(height: 8),
        Text(
          !needsShopPhotos
              ? 'Your logo appears at the top of your store and on every link you share.'
              : shop.isNotEmpty
                  ? '${shop.length} picture${shop.length == 1 ? '' : 's'} of your shop. '
                      'A dull or unclear one is often why a listing is not selling.'
                  : legacyCount > 0
                      ? 'Your shop photos were uploaded by an older version of BROKA. '
                          'Take new ones to replace them.'
                      : "Buyers see BROKA's logo and no photos of your shop yet.",
          style: CcText.caption,
        ),
      ]),
    );
  }
}

extension on String {
  String ifEmpty(String fallback) => isEmpty ? fallback : this;
}
