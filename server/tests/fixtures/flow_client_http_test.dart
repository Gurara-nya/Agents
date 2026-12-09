import 'dart:convert';
import 'dart:io';
import 'package:agents_client/data/autocomplete_models.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/data/remote_backend.dart';
import 'package:agents_client/state/process_parse.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('RemoteBackend consumes AgentsHost flow, file evidence and composer JSON over HTTP', () async {
    final fixture = jsonDecode(File('test/host_fixture.json').readAsStringSync()) as Map;
    final host = RemoteBackend(baseUrl: fixture['url'] as String, token: fixture['token'] as String, deviceName: 'contract');
    final room = fixture['room'] as String, turn = fixture['turn'] as String;
    final prefix = 'rooms/$room';
    await host.connect();
    expect((await host.capabilities()).has('members.partialHandoff'), isTrue);
    final excerpt = await host.previewProjectFile(fixture['project'] as String, 'quoted source.py', line: 2);
    expect(excerpt.startLine, 2);
    expect(excerpt.text?.startsWith('cited'), true);
    final relay = RemoteBackend(baseUrl: fixture['relay'] as String, token: fixture['token'] as String, deviceName: 'phone');
    final media = await relay.previewProjectFile(fixture['project'] as String, 'clip.wav');
    expect(media.kind, 'audio');
    final playback = await relay.mediaViewUrl(media.links['view-link']!);
    expect(playback.path, startsWith('/relay/api/v1/views/'));
    final reader = HttpClient();
    try {
      final req = await reader.getUrl(playback);
      req.headers.set('Range', 'bytes=0-3');
      final result = await req.close();
      expect(result.statusCode, 206);
      expect(await ascii.decoder.bind(result).join(), 'RIFF');
    } finally {
      reader.close(force: true);
      await relay.close();
    }
    final opt = await host.agentOptions(Vendor.openai, 'qa/provider-model');
    expect(opt.reasoningEfforts, ['low','high']);
    final settingsRoom = fixture['settingsRoom'] as String;
    final before = await host.agentSettings(settingsRoom, 'sol');
    final changed = await host.updateAgentSettings(settingsRoom, 'sol', {'model': opt.model, 'reasoningEffort': 'high'}, etag: before.etag);
    expect((changed.model, changed.reasoningEffort, changed.followsProfileDefault), (opt.model, 'high', false));
    await expectLater(host.updateAgentSettings(settingsRoom, 'sol', {'model': null}, etag: before.etag),
        throwsA(isA<BackendException>().having((e) => e.status, 'status', 412)));
    final reset = await host.updateAgentSettings(settingsRoom, 'sol', {'model': null}, etag: changed.etag);
    expect(reset.followsProfileDefault, isTrue);
    expect(reset.model, before.model);
    final echoed = host.events.where((e) => e is MessageCreated).cast<MessageCreated>()
        .firstWhere((e) => e.message.id == 'receipt-test').timeout(const Duration(seconds: 10));
    host.startEvents();
    final send = SendMessageRequest(clientMessageId: 'receipt-test', roomId: room,
        mode: SendMode.group, body: '核对 HTTP 回执');
    final receipt = await host.sendMessage(send);
    expect(receipt.message?.body, send.body);
    expect(receipt.message?.id, receipt.id);
    expect(receipt.run, isNull);
    expect((await host.sendMessage(send)).message?.createdAt, receipt.message!.createdAt);
    expect((await echoed).message.id, receipt.id);
    final large = List.filled(18000, '流场🚀').join();
    final ordered = host.events.where((e) => e is MessageCreated &&
        const {'large-json', 'after-large'}.contains(e.message.id))
        .cast<MessageCreated>().take(2).toList().timeout(const Duration(seconds: 15));
    await host.sendMessage(SendMessageRequest(clientMessageId: 'large-json', roomId: room, mode: SendMode.group, body: large));
    await host.sendMessage(SendMessageRequest(clientMessageId: 'after-large', roomId: room, mode: SendMode.group, body: 'end'));
    expect((await ordered).map((e) => e.message.id), ['large-json', 'after-large']);
    final snapshot = await host.loadRoom(room, bounded: true);
    expect(snapshot.view, isNotNull);
    expect(snapshot.roundsPage?.items.first.id, 'after-large');
    expect(snapshot.messages.singleWhere((m) => m.id == 'large-json').body, large);
    final command = await host.sendMessage(SendMessageRequest(clientMessageId: 'run-receipt', roomId: room,
        mode: SendMode.orchestrate, body: '核对安排'));
    expect(command.run?.rootMessageId, command.id);
    expect(command.run?.roomId, room);
    final follow = await host.sendMessage(SendMessageRequest(clientMessageId: 'run-follow', roomId: room,
        mode: SendMode.orchestrate, body: '继续', orchestrate: {'runId': command.run!.id}));
    expect(follow.run?.id, command.run!.id);
    final logs = await host.listRunLogs(room, command.run!.id);
    final sequences = logs.logs.map((e) => e.seq).toList();
    expect(sequences.length, greaterThan(1));
    expect(sequences, sequences.toSet().toList()..sort());
    final unpaired = RemoteBackend(baseUrl: fixture['url'] as String, deviceName: 'unpaired');
    await expectLater(unpaired.bootstrap(), throwsA(isA<BackendException>()
        .having((e) => e.status, 'status', 401)
        .having((e) => e.code, 'code', 'unauthorized')
        .having((e) => e.message, 'message', '设备需要配对')
        .having((e) => e.requestId, 'request id', isNotEmpty)));
    await unpaired.close();
    final page = await host.request('GET', '$prefix/messages?roundId=root');
    final msgs = (page['items'] as List).map((v) => Message.fromJson((v as Map).cast<String,Object?>())).toList();
    expect(msgs.first.meta['mode'], 'fanout');
    expect(msgs.last.processRef?.turnKey, turn);
    final graph = await host.request('GET', '$prefix/rounds/root/flow');
    expect((graph['edges'] as List).length, 2);
    final panel = await host.processPanel(room, turn);
    expect(panel.run.sourceId, 'root');
    final list = await host.processSteps(room, turn);
    expect(usageOf(list.items).output, 8);
    expect(actionOf(list.items.firstWhere((s) => s.group=='tools'))?.command, 'read notes');
    final raw = await host.request('GET','$prefix/turns/$turn/process/steps?fileFormat=structured');
    final steps = (raw['items'] as List).map((v)=>ProcessStep.fromJson((v as Map).cast<String,Object?>())).toList();
    final files = filesOf(steps,(id)=>null);
    expect(files.firstWhere((f)=>f.path=='work/中文.py').additions,2);
    final recorded = await host.request('GET','$prefix/turns/$turn/process/files');
    expect(recorded['changedCount'],1);
    final cfg = await host.autocompleteSettings();
    final catalog = await host.autocompleteCatalog();
    expect(catalog.providers.length,4);
    final url=fixture['provider'] as String;
    final saved=await host.updateAutocompleteSettings({
      'enabled':true,'provider':'openai_compat','includeWorkspaceFiles':false,
      'providers':{'openai_compat':{'baseUrl':url,'model':'synthetic-mini','apiKey':'synthetic-test-credential'}}
    }, ifMatch:cfg.etag);
    expect(saved.activeProvider.hasApiKey,true);
    expect((await host.autocompleteModels()).models.first.id,'synthetic-mini');
    expect((await host.autocompleteTest()).ok,true);
    final input=AutocompletePredictRequest(prefix:'请补充',roomId:room);
    final suggestion=await host.predictAutocomplete(input);
    expect(suggestion.mode,'ai');
    expect(suggestion.completion,'验收结果');
    expect((await host.predictAutocomplete(input)).fromCache,true);
    expect((await host.recordAutocompleteEvent('accept',chars:4,roomId:room)).charsAccepted,4);
    expect((await host.autocompleteStats()).cacheHits,1);
    expect((await host.resetAutocompleteStats()).predictions,0);
    await host.close();
    File('test/host_contract_receipt.json').writeAsStringSync(jsonEncode({
      'rootMode':msgs.first.meta['mode'], 'files':recorded['changedCount'], 'completionMode':suggestion.mode,
    }));
  });
}
