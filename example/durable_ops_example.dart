// Run against a NEW, dedicated directory. Never point this demo at app data.
import 'dart:io';

import 'package:durable_ops/durable_ops.dart';
import 'package:hive_ce/hive_ce.dart';

const tenant = 'demo';
const operationId = 'create-project';
const projectBox = 'demo_projects';
const taskBox = 'demo_tasks';

OperationRequest request() => OperationRequest(
      tenantId: tenant,
      opId: operationId,
      opType: 'create-project',
      schemaVersion: 1,
      payload: {'project': 'p1', 'task': 't1'},
      manifest: [
        EffectManifestEntry(
          effectId: 'project',
          kind: EffectKind.createRecord,
          box: projectBox,
          recordKey: 'p1',
          afterImage: {'id': 'p1', 'title': 'My project'},
        ),
        EffectManifestEntry(
          effectId: 'task',
          kind: EffectKind.createRecord,
          box: taskBox,
          recordKey: 't1',
          afterImage: {'id': 't1', 'project': 'p1', 'title': 'First task'},
        ),
      ],
    );

/// Deliberately tiny handler, for just two create effects and one tenant.
/// It must not be reused unchanged with arbitrary live datasets.
class DemoHandler implements OperationHandler {
  DemoHandler(this.storage, this.journal)
      : writer = DurableWriter(storage),
        stamps = StampProbe(JournalOperationDirectory(journal));

  final StorageCoordinator storage;
  final OperationJournal journal;
  final DurableWriter writer;
  final StampProbe stamps;

  @override
  String get opType => 'create-project';

  @override
  Set<int> get supportedSchemaVersions => const {1};

  // All writers to the two demo boxes are this handler, and the command
  // permits only one invocation at a time with an OS-level file lock.
  // An open, successfully read managed box is the observation boundary.
  // In an application with concurrent writers, do not copy this attestation:
  // prove the required writer coverage and acquire the shared locks first.
  Future<EffectProbe> inspect(
      JournalEntry entry, EffectManifestEntry effect) async {
    final box = await storage.openManaged<String>(effect.box);
    final raw = box.get(effect.recordKey);
    RecordObservation observation;
    if (raw == null) {
      observation = box.containsKey(effect.recordKey)
          ? RecordObservation.unreadable('null stored record')
          : RecordObservation.absent();
    } else {
      try {
        final image = FrozenValue.fromStored(raw).asMap();
        observation = RecordObservation.present(
          imageHash: effectImageHash(image),
          stamps: OpStamps.fromStored(image['opStamps']),
          createdByOpId: image['opId'] as String?,
        );
      } catch (error) {
        observation = RecordObservation.unreadable(error.toString());
      }
    }
    final assessment = await stamps.assess(
      entry: entry,
      effect: effect,
      observed: observation,
      context: const ProbeContext.attested(
        writersAccountedFor: true,
        boxVerified: true,
      ),
    );
    return StampProbe.toEffectProbe(effect.effectId, assessment);
  }

  Future<JournalEntry> entryFor(OperationIntent intent) async {
    final entry = (await journal.read(intent.tenantId, intent.opId))?.entry;
    if (entry == null) throw StateError('Missing journal entry.');
    return entry;
  }

  @override
  Future<List<EffectProbe>> probe(OperationIntent intent) async {
    final entry = await entryFor(intent);
    return [
      for (final effect in intent.manifest) await inspect(entry, effect),
    ];
  }

  @override
  Future<void> applyEffect(OperationIntent intent, String effectId) async {
    final effect = intent.manifest.singleWhere((e) => e.effectId == effectId);
    if (intent.tenantId != tenant ||
        effect.kind != EffectKind.createRecord ||
        !{projectBox, taskBox}.contains(effect.box)) {
      throw StateError('Unsupported demo effect.');
    }
    final observed = await inspect(await entryFor(intent), effect);
    if (observed.status == EffectStatus.present) return;
    if (observed.status != EffectStatus.missing) {
      throw StateError('Cannot safely apply $effectId: ${observed.detail}');
    }
    final box = await storage.openManaged<String>(effect.box);
    final record = FrozenValue.freeze({
      ...effect.afterImage!,
      'opId': intent.opId,
      'opStamps': OpStamps.empty.withStamp(intent.opId, intent.seq).toStored(),
    });
    final result = await writer.putFrozen(box, effect.recordKey, record);
    result.requireApplied(box.name, effect.recordKey);
  }

  @override
  Future<void> sealEffects(OperationIntent intent) async {
    for (final name in intent.manifest.map((effect) => effect.box).toSet()) {
      final box = await storage.openManaged<String>(name);
      await box.flush();
    }
  }

  @override
  Future<List<HandoverProbe>> verifyHandover(OperationIntent intent) async =>
      const [];

  @override
  Future<void> materialise(OperationIntent intent) async {
    if (intent.obligations.isNotEmpty) {
      throw UnsupportedError('The demo supports local effects only.');
    }
  }
}

Future<void> main(List<String> args) async {
  if (args.length != 2 || !{'prepare', 'recover'}.contains(args[0])) {
    stderr.writeln('Usage: dart run example/durable_ops_example.dart '
        '<prepare|recover> <dedicated-directory>');
    exitCode = 64;
    return;
  }
  final directory = await Directory(args[1]).create(recursive: true);
  final lock =
      await File('${directory.path}/demo.lock').open(mode: FileMode.append);
  // Fail if another invocation is active. The demo owns its data exclusively.
  await lock.lock(FileLock.exclusive);
  Hive.init(directory.path);
  final storage = StorageCoordinator.instance;
  final journal = OperationJournal(storage, DurableCounters(storage));
  final handler = DemoHandler(storage, journal);
  try {
    if (args[0] == 'prepare') {
      final result = await journal.accept(request());
      if (result.duplicate) {
        throw StateError('Use a new directory or run recover.');
      }
      final intent = result.entry!.intent;
      await handler.applyEffect(intent, 'project');
      stdout.writeln('Accepted and flushed intent; project persisted; '
          'task deliberately not written.');
      stdout.writeln('Exiting before marking the operation applied.');
      // Deliberately exit without a graceful Hive close or an applied marker.
      // The OS releases the lock. This models process interruption, not power loss.
      exit(0);
    }
    final before = (await journal.read(tenant, operationId))?.entry;
    if (before == null) throw StateError('Run prepare first.');
    final engine = RecoveryEngine(storage, journal, [handler]);
    final report = await engine.recoverTenant(tenant);
    for (final item in report.items) {
      stdout.writeln('${item.opId}: ${item.decision.name}; '
          'effects applied: ${item.appliedEffects.join(", ")}');
    }
    final after = (await journal.read(tenant, operationId))?.entry;
    for (final effect in before.intent.manifest) {
      final box = await storage.openManaged<String>(effect.box);
      stdout.writeln('${effect.box}/${effect.recordKey}: '
          '${box.get(effect.recordKey)}');
      if (box.get(effect.recordKey) == null) exitCode = 1;
    }
    stdout.writeln('Journal state: ${after?.state.wire}');
    if (after?.state != OperationState.closed || report.hasUnresolved) {
      exitCode = 1;
    }
  } finally {
    await storage.closeAll();
    await lock.unlock();
    await lock.close();
  }
}
