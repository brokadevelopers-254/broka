// One preparation session shared by the review, provider and preparation
// steps. Reused across back/forward navigation so the session id stays
// constant and persistence updates one preparation row, never a duplicate.
import '../counterparty_details.dart' show TransactionRole;
import '../transaction_preparation.dart' show ProviderTarget;
import 'deal_context.dart';
import 'preparation_context_repository.dart';

class PreparationSession {
  PreparationSession({
    required this.id,
    required this.context,
    required this.target,
    required this.repository,
    this.lifecycle = PreparationLifecycle.draft,
    String? initialName,
    String? initialPhone,
    String initialEmail = '',
  })  : fullName = initialName ?? context.counterpartyName,
        phone = initialPhone ?? context.counterpartyPhone ?? '',
        email = initialEmail;

  factory PreparationSession.create({
    required EscrowDealContext context,
    required ProviderTarget target,
    required PreparationContextRepository repository,
    PreparationLifecycle lifecycle = PreparationLifecycle.draft,
  }) {
    final id = newPreparationSessionId();
    final cached = PreparationContextRepository.cachedContact(id);
    return PreparationSession(
      id: id,
      context: context,
      target: target,
      repository: repository,
      lifecycle: lifecycle,
      initialName: cached?['fullName'] ?? context.counterpartyName,
      initialPhone: cached?['phone'] ?? context.counterpartyPhone ?? '',
      initialEmail: cached?['email'] ?? '',
    );
  }

  /// Rehydrates a session for the same [sessionId] (e.g. re-entering the
  /// preparation step for the same deal context after going back).
  factory PreparationSession.resume({
    required String id,
    required EscrowDealContext context,
    required ProviderTarget target,
    required PreparationContextRepository repository,
    PreparationLifecycle lifecycle = PreparationLifecycle.draft,
  }) {
    final cached = PreparationContextRepository.cachedContact(id);
    return PreparationSession(
      id: id,
      context: context,
      target: target,
      repository: repository,
      lifecycle: lifecycle,
      initialName: cached?['fullName'] ?? context.counterpartyName,
      initialPhone: cached?['phone'] ?? context.counterpartyPhone ?? '',
      initialEmail: cached?['email'] ?? '',
    );
  }

  final String id;
  final ProviderTarget target;
  final PreparationContextRepository repository;

  EscrowDealContext context;
  PreparationLifecycle lifecycle;
  String fullName;
  String phone;
  String email;

  TransactionRole? get initialTransactionRole => switch (context.role) {
        'buyer' => TransactionRole.buying,
        'seller' => TransactionRole.selling,
        _ => null,
      };

  /// Keeps typed contact fields on this device only, so popping back to a
  /// previous step and coming forward again does not erase them.
  void rememberContact({required String fullName, required String phone, required String email}) {
    this.fullName = fullName;
    this.phone = phone;
    this.email = email;
    PreparationContextRepository.cacheContact(
      id,
      fullName: fullName,
      phone: phone,
      email: email,
    );
  }

  Future<void> persist({PreparationLifecycle? status}) async {
    if (status != null) lifecycle = status;
    await repository.syncMetadata(
      sessionId: id,
      context: context,
      target: target,
      lifecycle: lifecycle,
    );
  }

  Future<void> markDetailsConfirmed() => persist(
        status: context.hasItem && context.hasAmount && context.hasRole
            ? PreparationLifecycle.detailsConfirmed
            : PreparationLifecycle.draft,
      );

  Future<void> markReadyForProvider() => persist(
        status: PreparationLifecycle.readyForProvider,
      );
}
