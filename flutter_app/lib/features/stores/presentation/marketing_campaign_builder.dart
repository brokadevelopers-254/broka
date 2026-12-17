part of 'marketing_studio_screen.dart';

// ── Builder ─────────────────────────────────────────────────────────────────

class CampaignBuilderScreen extends StatefulWidget {
  const CampaignBuilderScreen(
      {super.key, required this.store, required this.repo, this.initialPlatforms});
  final Store store;
  final StoresRepository repo;

  /// Platforms already chosen (the Studio's "Where will you post it?").
  /// Null or empty: WhatsApp, as before.
  final Set<CampaignPlatform>? initialPlatforms;

  @override
  State<CampaignBuilderScreen> createState() => _CampaignBuilderScreenState();
}

class _CampaignBuilderScreenState extends State<CampaignBuilderScreen> {
  final _audience = TextEditingController();
  final _instructions = TextEditingController();
  final _cta = TextEditingController();
  final _productSearch = TextEditingController();

  bool _wholeStore = true;
  List<StoreProduct> _products = const [];
  bool _productsLoading = true;
  String? _productsError;
  final Set<String> _selected = {};

  CampaignObjective _objective = CampaignObjective.storefront;
  final Set<CampaignPlatform> _platforms = {CampaignPlatform.whatsapp};
  CampaignTone _tone = CampaignTone.friendly;
  String _language = CampaignLanguage.en;
  String? _format;

  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final chosen = widget.initialPlatforms;
    if (chosen != null && chosen.isNotEmpty) {
      _platforms
        ..clear()
        ..addAll(chosen);
    }
    _loadProducts();
  }

  @override
  void dispose() {
    _audience.dispose();
    _instructions.dispose();
    _cta.dispose();
    _productSearch.dispose();
    super.dispose();
  }

  Future<void> _loadProducts() async {
    setState(() {
      _productsLoading = true;
      _productsError = null;
    });
    // Only live products: the server refuses to promote anything buyers
    // can't see right now, so offering them here would only fail later.
    // The server's page ceiling: everything a seller can promote in one
    // campaign is reachable here, not just the first fifty products.
    final result = await widget.repo.getOwnerProducts(widget.store.id,
        state: StoreProductState.live, limit: 100);
    if (!mounted) return;
    setState(() {
      _productsLoading = false;
      switch (result) {
        case Success(:final data):
          _products = data.items;
        case Failure(:final message):
          _productsError = message;
      }
    });
  }

  bool get _needsProduct =>
      _objective == CampaignObjective.product ||
      _objective == CampaignObjective.newStock ||
      _objective == CampaignObjective.discount;

  /// The shapes this campaign's platform actually offers. With several
  /// platforms selected there is no single list - each gets its natural
  /// shape - so the picker only appears for one.
  List<String> get _availableFormats => switch (_platforms.length) {
        1 => switch (_platforms.single) {
            CampaignPlatform.whatsapp => const ['message', 'status'],
            CampaignPlatform.instagram => const [
                'caption',
                'story',
                'carousel'
              ],
            CampaignPlatform.tiktok => const ['script', 'video_plan'],
            CampaignPlatform.facebook => const ['post', 'story'],
            CampaignPlatform.x => const ['post'],
          },
        _ => const [],
      };

  static String _formatLabel(String format) => switch (format) {
        'message' => 'Chat message',
        'status' => 'Status',
        'caption' => 'Caption',
        'story' => 'Story',
        'carousel' => 'Carousel',
        'script' => 'Script',
        'video_plan' => 'Video plan',
        'post' => 'Post',
        _ => format,
      };

  String? _validate() {
    if (_platforms.isEmpty) return 'Choose at least one platform.';
    if (_needsProduct && _wholeStore) {
      // The server refuses a product objective without products; saying so
      // here points at the picker rather than at a hidden requirement.
      return 'This objective needs a product. Choose "Products" above and pick what to promote.';
    }
    if (!_wholeStore && _selected.isEmpty)
      return 'Choose the product or products to promote.';
    if (_selected.length > 10)
      return 'Choose at most 10 products for one campaign.';
    if (_objective == CampaignObjective.discount &&
        _instructions.text.trim().isEmpty) {
      return 'Describe the real discount (for example "10% off until Friday"). '
          "BROKA won't invent one.";
    }
    return null;
  }

  Future<void> _submit({required bool generate}) async {
    final problem = _validate();
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await widget.repo.createCampaign(
      widget.store.id,
      objective: _objective.value,
      productIds: _wholeStore ? const [] : _selected.toList(),
      platforms: _platforms.map((p) => p.value).toList(),
      audience: _audience.text,
      tone: _tone.value,
      language: _language,
      instructions: _instructions.text,
      cta: _cta.text,
      creativeFormat: _format,
      generate: generate,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    switch (result) {
      case Success(:final data):
        Navigator.of(context).pop(data);
      case Failure(:final message):
        setState(() => _error = message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final visible = _products.where((p) {
      final term = _productSearch.text.trim().toLowerCase();
      return term.isEmpty || p.listing.name.toLowerCase().contains(term);
    }).toList();

    // 2026-12-14, asked from a phone: the builder was a plain form on a flat
    // background, unlike every screen around it. It sits on Home's
    // constellation now, with Zeno at the top, each step in a numbered glass
    // card, the campaign's goals as tiles, and the brief read back before
    // anything is generated. What is asked, and sent, is unchanged.
    return Scaffold(
      backgroundColor: BrokaColors.bg,
      body: ConstellationBackground(
        // One still frame: the starfield, without a ticker running under a
        // long form of text fields.
        animate: false,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: Alignment.topCenter,
              radius: 1.2,
              colors: [BrokaColors.neonPurple.withOpacity(0.16), Colors.transparent],
              stops: const [0.0, 0.6],
            ),
          ),
          child: SafeArea(
            bottom: false,
            child: Column(children: [
              _header(),
              Expanded(
                child: ListView(
                  key: const Key('campaign-builder-list'),
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
                  children: [
                    _intro(),
                    _StepCard(
                      number: 1,
                      title: 'What to promote',
                      subtitle: 'The whole shop, or products buyers can see now.',
                      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        Row(children: [
                          Expanded(
                              child: _Choice(
                            key: const Key('promote-store'),
                            label: 'Whole store',
                            icon: Icons.storefront_rounded,
                            selected: _wholeStore,
                            onTap: () => setState(() => _wholeStore = true),
                          )),
                          const SizedBox(width: 10),
                          Expanded(
                              child: _Choice(
                            key: const Key('promote-products'),
                            label: _selected.isEmpty ? 'Products' : 'Products (${_selected.length})',
                            icon: Icons.inventory_2_outlined,
                            selected: !_wholeStore,
                            onTap: () => setState(() => _wholeStore = false),
                          )),
                        ]),
                        if (!_wholeStore) ...[
                          const SizedBox(height: 12),
                          TextField(
                            key: const Key('campaign-product-search'),
                            controller: _productSearch,
                            onChanged: (_) => setState(() {}),
                            style: const TextStyle(color: BrokaColors.textHigh),
                            decoration: _fieldDecoration('Search your live products', Icons.search_rounded),
                          ),
                          const SizedBox(height: 8),
                          if (_productsLoading)
                            const Padding(
                                padding: EdgeInsets.all(18),
                                child: Center(child: CircularProgressIndicator(color: BrokaColors.gold)))
                          else if (_productsError != null)
                            Column(children: [
                              Text(_productsError!,
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5)),
                              const SizedBox(height: 8),
                              OutlinedButton(onPressed: _loadProducts, child: const Text('Try again')),
                            ])
                          else if (_products.isEmpty)
                            const Text('No live products yet. A product buyers can see is one you can promote.',
                                style: TextStyle(color: BrokaColors.textMid, fontSize: 13, height: 1.4))
                          else
                            for (final product in visible)
                              _ProductChoice(
                                key: Key('campaign-product-${product.id}'),
                                product: product,
                                selected: _selected.contains(product.id),
                                onTap: () => setState(() {
                                  if (!_selected.remove(product.id)) _selected.add(product.id);
                                }),
                              ),
                        ],
                      ]),
                    ),
                    _StepCard(
                      number: 2,
                      title: 'What it should do',
                      subtitle: _objective.hint,
                      child: LayoutBuilder(builder: (context, box) {
                        // Two tiles a row on a phone, one when the text is
                        // large enough that two would cut the words.
                        final scale = MediaQuery.textScalerOf(context).scale(10) / 10;
                        final perRow = box.maxWidth / scale >= 280 ? 2 : 1;
                        final width = (box.maxWidth - 8 * (perRow - 1)) / perRow;
                        return Wrap(spacing: 8, runSpacing: 8, children: [
                          for (final objective in CampaignObjective.values)
                            SizedBox(
                              width: width,
                              child: _GoalTile(
                                key: Key('objective-${objective.value}'),
                                label: objective.label,
                                icon: _goalIcon(objective),
                                selected: _objective == objective,
                                onTap: () => setState(() {
                                  _objective = objective;
                                  // Objectives that are about a product need one
                                  // chosen; switch the picker on so the form asks.
                                  if (_needsProduct && _wholeStore) _wholeStore = false;
                                }),
                              ),
                            ),
                        ]);
                      }),
                    ),
                    _StepCard(
                      number: 3,
                      title: 'Where you will post it',
                      subtitle: 'Each platform gets its own shape and length - not the same copy five times.',
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Wrap(spacing: 8, runSpacing: 8, children: [
                          for (final platform in CampaignPlatform.values)
                            _ChannelChip(
                              key: Key('platform-${platform.value}'),
                              label: platform.label,
                              icon: _PlanPromotionState.look(platform).icon,
                              color: _PlanPromotionState.look(platform).color,
                              selected: _platforms.contains(platform),
                              onTap: () => setState(() {
                                if (!_platforms.remove(platform)) _platforms.add(platform);
                                if (_format != null && !_availableFormats.contains(_format)) {
                                  _format = null;
                                }
                              }),
                            ),
                        ]),
                        if (_availableFormats.isNotEmpty) ...[
                          const SizedBox(height: 14),
                          const Text('CREATIVE FORMAT',
                              style: TextStyle(color: CcColors.inkFaint, fontSize: 10.5,
                                  fontWeight: FontWeight.w800, letterSpacing: 1.2)),
                          const SizedBox(height: 8),
                          Wrap(spacing: 8, runSpacing: 8, children: [
                            for (final format in _availableFormats)
                              _Chip(
                                key: Key('creative-format-$format'),
                                label: _formatLabel(format),
                                selected: _format == format,
                                onTap: () => setState(() => _format = _format == format ? null : format),
                              ),
                          ]),
                          const SizedBox(height: 6),
                          const Text('Choose one, or leave it to BROKA.',
                              style: TextStyle(color: CcColors.inkFaint, fontSize: 12)),
                        ] else if (_platforms.length > 1) ...[
                          const SizedBox(height: 8),
                          const Text('With several platforms, each gets its natural format.',
                              style: TextStyle(color: CcColors.inkFaint, fontSize: 12)),
                        ],
                      ]),
                    ),
                    _StepCard(
                      number: 4,
                      title: 'Voice and language',
                      subtitle: 'How it should sound to your buyers.',
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Wrap(spacing: 8, runSpacing: 8, children: [
                          for (final tone in CampaignTone.values)
                            _Chip(
                              label: tone.label,
                              selected: _tone == tone,
                              onTap: () => setState(() => _tone = tone),
                            ),
                        ]),
                        const SizedBox(height: 12),
                        Wrap(spacing: 8, runSpacing: 8, children: [
                          for (final language in CampaignLanguage.values)
                            _Chip(
                              key: Key('language-$language'),
                              label: CampaignLanguage.label(language),
                              selected: _language == language,
                              onTap: () => setState(() => _language = language),
                            ),
                        ]),
                      ]),
                    ),
                    _StepCard(
                      number: 5,
                      title: 'Anything else?',
                      subtitle: 'All optional. BROKA uses only what you give it.',
                      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        TextField(
                          key: const Key('campaign-cta'),
                          controller: _cta,
                          maxLength: 160,
                          style: const TextStyle(color: BrokaColors.textHigh),
                          decoration: _fieldDecoration('Call to action', Icons.touch_app_outlined,
                              hint: 'e.g. Open the link and order today'),
                        ),
                        const SizedBox(height: 6),
                        TextField(
                          key: const Key('campaign-audience'),
                          controller: _audience,
                          maxLength: 120,
                          style: const TextStyle(color: BrokaColors.textHigh),
                          decoration: _fieldDecoration('Who it is for', Icons.groups_outlined,
                              hint: 'e.g. Students in Kisumu'),
                        ),
                        const SizedBox(height: 6),
                        TextField(
                          key: const Key('campaign-instructions'),
                          controller: _instructions,
                          maxLength: 600,
                          maxLines: 4,
                          style: const TextStyle(color: BrokaColors.textHigh),
                          decoration: _fieldDecoration('Instructions', Icons.edit_note_rounded,
                              hint: 'e.g. Mention that we deliver same day. The discount is 10% off until Friday.'),
                        ),
                        const SizedBox(height: 4),
                        const Text(
                          'BROKA will not add warranties, specifications, discounts or delivery promises '
                          'that you have not given it.',
                          style: TextStyle(color: CcColors.inkFaint, fontSize: 11.5, height: 1.4),
                        ),
                      ]),
                    ),
                    _brief(),
                    if (_error != null) ...[
                      const SizedBox(height: 14),
                      CcNotice(
                        key: const Key('campaign-error'),
                        tone: CcTone.danger,
                        icon: Icons.error_outline_rounded,
                        text: _error!,
                      ),
                    ],
                    const SizedBox(height: 16),
                    CcButton(
                      key: const Key('generate-campaign'),
                      label: _busy ? 'Writing your campaign...' : 'Generate campaign',
                      icon: Icons.auto_awesome_rounded,
                      expand: true,
                      busy: _busy,
                      onPressed: _busy ? null : () => _submit(generate: true),
                    ),
                    const SizedBox(height: 8),
                    CcButton(
                      key: const Key('save-campaign-draft'),
                      label: 'Save as a draft',
                      kind: CcButtonKind.secondary,
                      expand: true,
                      onPressed: _busy ? null : () => _submit(generate: false),
                    ),
                    const SizedBox(height: 10),
                    const Text(
                      'Generating can take up to half a minute. If the AI provider is unavailable, '
                      'BROKA writes the campaign from your product details and says so.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: CcColors.inkFaint, fontSize: 11.5, height: 1.4),
                    ),
                  ],
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }

  /// Home's header language: a bare back chevron, Zeno's face, a glowing
  /// title and what it is for.
  Widget _header() => Padding(
        padding: const EdgeInsets.fromLTRB(4, 6, 16, 8),
        child: Row(children: [
          IconButton(
            tooltip: 'Back',
            onPressed: () => Navigator.maybePop(context),
            icon: const Icon(Icons.arrow_back_ios_new_rounded, color: BrokaColors.textHigh, size: 19),
          ),
          const ZenoAvatar(size: 36, glow: true),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              const ZoneGlowText('New campaign',
                  gradient: [BrokaColors.neonPurple, BrokaColors.neonBlue],
                  fontSize: 17,
                  maxLines: 1,
                  letterSpacing: 1.2),
              const SizedBox(height: 2),
              Text('For ${widget.store.name} · Zeno writes it',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: BrokaColors.textMid, fontSize: 11.5)),
            ]),
          ),
        ]),
      );

  Widget _intro() => Container(
        key: const Key('campaign-intro'),
        margin: const EdgeInsets.only(bottom: 14),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          gradient: LinearGradient(colors: [
            BrokaColors.neonPurple.withOpacity(0.22),
            BrokaColors.neonBlue.withOpacity(0.10),
          ]),
          border: Border.all(color: BrokaColors.neonPurple.withOpacity(0.45)),
          boxShadow: [BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.18), blurRadius: 18)],
        ),
        child: const Row(children: [
          Icon(Icons.campaign_rounded, color: BrokaColors.textHigh, size: 26),
          SizedBox(width: 12),
          Expanded(
            child: Text(
              'Five quick steps. Zeno writes a campaign for each platform from your real products '
              '- nothing made up.',
              style: TextStyle(color: BrokaColors.textHigh, fontSize: 13, height: 1.4, fontWeight: FontWeight.w600),
            ),
          ),
        ]),
      );

  /// The choices so far, read back in a line each, before anything is
  /// generated: a campaign that will be written for the wrong platform is
  /// easier to catch here than after half a minute's wait.
  Widget _brief() {
    final what = _wholeStore
        ? 'The whole store'
        : (_selected.isEmpty
            ? 'Products - none chosen yet'
            : '${_selected.length} product${_selected.length == 1 ? '' : 's'}');
    final where = _platforms.isEmpty
        ? 'No platform yet'
        : [for (final p in CampaignPlatform.values) if (_platforms.contains(p)) p.label].join(', ');
    Widget line(IconData icon, String label, String value) => Padding(
          padding: const EdgeInsets.only(top: 7),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(icon, size: 15, color: BrokaColors.neonCyan),
            const SizedBox(width: 8),
            SizedBox(
                width: 64,
                child: Text(label, style: const TextStyle(color: BrokaColors.textMid, fontSize: 12))),
            Expanded(
                child: Text(value,
                    style: const TextStyle(color: BrokaColors.textHigh, fontSize: 12.5, fontWeight: FontWeight.w700))),
          ]),
        );
    return Container(
      key: const Key('campaign-brief'),
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: BrokaColors.bgCard.withOpacity(0.78),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: BrokaColors.neonCyan.withOpacity(0.35)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Row(children: [
          Icon(Icons.auto_awesome_rounded, size: 16, color: BrokaColors.neonCyan),
          SizedBox(width: 7),
          Text('YOUR BRIEF',
              style: TextStyle(color: BrokaColors.neonCyan, fontSize: 11, fontWeight: FontWeight.w800, letterSpacing: 1.3)),
        ]),
        line(Icons.storefront_rounded, 'Promote', what),
        line(Icons.flag_rounded, 'Goal', _objective.label),
        line(Icons.send_rounded, 'Post on', where),
        line(Icons.record_voice_over_rounded, 'Voice', '${_tone.label} · ${CampaignLanguage.label(_language)}'),
      ]),
    );
  }

  static IconData _goalIcon(CampaignObjective o) => switch (o) {
        CampaignObjective.newStore => Icons.waving_hand_rounded,
        CampaignObjective.product => Icons.star_rounded,
        CampaignObjective.newStock => Icons.new_releases_rounded,
        CampaignObjective.discount => Icons.local_offer_rounded,
        CampaignObjective.awareness => Icons.campaign_rounded,
        CampaignObjective.seasonal => Icons.celebration_rounded,
        CampaignObjective.storefront => Icons.storefront_rounded,
        CampaignObjective.enquiries => Icons.forum_rounded,
      };

  InputDecoration _fieldDecoration(String label, IconData icon,
          {String? hint}) =>
      InputDecoration(
        labelText: label,
        hintText: hint,
        hintStyle: const TextStyle(color: CcColors.inkFaint, fontSize: 13),
        labelStyle: const TextStyle(color: BrokaColors.textMid),
        prefixIcon: Icon(icon, color: BrokaColors.textMid, size: 19),
        filled: true,
        fillColor: BrokaColors.bgCard.withOpacity(0.55),
        counterStyle: const TextStyle(color: CcColors.inkFaint, fontSize: 11),
        border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(14),
            borderSide: BorderSide(color: BrokaColors.border)),
        enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(14),
            borderSide: BorderSide(color: BrokaColors.border)),
      );
}

class _Choice extends StatelessWidget {
  const _Choice(
      {super.key,
      required this.label,
      required this.icon,
      required this.selected,
      required this.onTap});
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        child: CcTile(
          tone: CcTone.brand,
          selected: selected,
          onTap: onTap,
          onCanvas: true,
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 10),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(icon, size: 18, color: selected ? CcColors.violetInk : CcColors.inkMuted),
            const SizedBox(width: 7),
            Flexible(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: selected ? CcColors.ink : CcColors.inkSoft,
                      fontSize: 13,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w600)),
            ),
          ]),
        ),
      );
}

class _Chip extends StatelessWidget {
  const _Chip(
      {super.key,
      required this.label,
      required this.selected,
      required this.onTap});
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => CcChip(label: label, selected: selected, onTap: onTap);
}

class _ProductChoice extends StatelessWidget {
  const _ProductChoice(
      {super.key,
      required this.product,
      required this.selected,
      required this.onTap});
  final StoreProduct product;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final image = product.listing.photos.isNotEmpty
        ? product.listing.photos.first.thumb
        : null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: selected ? CcTone.brand.fill() : CcColors.raised,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(CcRadius.md),
          side: BorderSide(
              color: selected ? CcColors.violet.withOpacity(0.8) : CcColors.hairline),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Row(children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(9),
                child: SizedBox(
                    width: 46,
                    height: 46,
                    child: image == null
                        ? Container(
                            color: BrokaColors.bgMid,
                            child: const Icon(
                                Icons.image_not_supported_outlined,
                                color: CcColors.inkFaint,
                                size: 18))
                        : BrokaImage(image, fit: BoxFit.cover)),
              ),
              const SizedBox(width: 10),
              Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    Text(product.listing.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: BrokaColors.textHigh,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600)),
                    Text(product.listing.priceFormatted,
                        style: CcText.price.copyWith(fontSize: 12.5)),
                  ])),
              Icon(
                  selected ? Icons.check_circle_rounded : Icons.circle_outlined,
                  color: selected ? CcColors.violetInk : CcColors.inkFaint,
                  size: 22),
            ]),
          ),
        ),
      ),
    );
  }
}

/// One step of the builder: a numbered glass card - the number in Zeno's
/// gradient, a title, a line on what it is for, and the choices.
class _StepCard extends StatelessWidget {
  const _StepCard({required this.number, required this.title, required this.subtitle, required this.child});
  final int number;
  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 14),
        decoration: BoxDecoration(
          color: BrokaColors.bgCard.withOpacity(0.72),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: BrokaColors.border),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              width: 26,
              height: 26,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: const LinearGradient(colors: [BrokaColors.neonPurple, BrokaColors.neonBlue]),
                boxShadow: [BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.4), blurRadius: 10)],
              ),
              child: Text('$number',
                  style: const TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w900)),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title,
                    style: const TextStyle(color: BrokaColors.textHigh, fontSize: 15, fontWeight: FontWeight.w800)),
                const SizedBox(height: 2),
                Text(subtitle, style: const TextStyle(color: BrokaColors.textMid, fontSize: 12, height: 1.35)),
              ]),
            ),
          ]),
          const SizedBox(height: 12),
          child,
        ]),
      );
}

/// A goal for the campaign: its icon and name in a tile, lit when chosen.
class _GoalTile extends StatelessWidget {
  const _GoalTile({super.key, required this.label, required this.icon, required this.selected, required this.onTap});
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        child: AnimatedContainer(
          duration: BrokaMotion.of(context, BrokaMotion.quick),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            gradient: selected
                ? LinearGradient(colors: [
                    BrokaColors.neonPurple.withOpacity(0.32),
                    BrokaColors.neonBlue.withOpacity(0.18),
                  ])
                : null,
            color: selected ? null : CcColors.raised,
            border: Border.all(
                color: selected ? BrokaColors.neonPurple.withOpacity(0.85) : CcColors.hairline,
                width: selected ? 1.4 : 1),
            boxShadow: selected
                ? [BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.25), blurRadius: 12)]
                : null,
          ),
          child: CcPressable(
            onTap: onTap,
            radius: 14,
            child: Container(
              // Two lines' height for every tile, so a row reads as a grid.
              constraints: BoxConstraints(minHeight: MediaQuery.textScalerOf(context).scale(56)),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
              child: Row(children: [
                Icon(icon, size: 18, color: selected ? Colors.white : CcColors.inkMuted),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: selected ? CcColors.ink : CcColors.inkSoft,
                          fontSize: 12.5,
                          height: 1.25,
                          fontWeight: selected ? FontWeight.w800 : FontWeight.w600)),
                ),
              ]),
            ),
          ),
        ),
      );
}
