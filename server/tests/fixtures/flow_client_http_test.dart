import 'dart:convert';
import 'dart:io';
import 'package:agents_client/data/autocomplete_models.dart';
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
