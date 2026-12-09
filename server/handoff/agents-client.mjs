/** Transport-only example for browser/Node fetch. base is the host root (optionally after a proxy prefix). */
export class HostError extends Error {
  constructor(status, envelope) {
    super(envelope.error || 'Host request failed');
    this.status = status;
    this.code = envelope.code;
    this.requestId = envelope.requestId;
    this.details = envelope.details || {};
  }
}

export class AgentsClient {
  constructor(base = 'http://127.0.0.1:18820', token = '') {
    this.base = base.replace(/\/+$/, '');
    this.token = token;
  }

  url(path, query = {}) {
    const prefix = path.startsWith('/api/v1/') ? '' : '/api/v1/';
    const u = new URL(this.base + prefix + path);
    for (const [key, value] of Object.entries(query)) {
      if (value !== undefined && value !== null) u.searchParams.set(key, String(value));
    }
    return u;
  }

  async response(method, path, { query, json, bytes, headers = {}, signal } = {}) {
    const requestHeaders = new Headers(headers);
    if (this.token) requestHeaders.set('Authorization', 'Bearer ' + this.token);
    if (json !== undefined) requestHeaders.set('Content-Type', 'application/json');
    if (bytes !== undefined) requestHeaders.set('Content-Type', 'application/octet-stream');
    const response = await fetch(this.url(path, query), {
      method, headers: requestHeaders, body: json === undefined ? bytes : JSON.stringify(json), signal,
    });
    if (!response.ok && response.status !== 304) {
      let failure = {};
      try { failure = await response.json(); } catch { failure.error = response.statusText; }
      throw new HostError(response.status, failure);
    }
    return response;
  }

  async json(method, path, options) {
    const r = await this.response(method, path, options);
    return r.status === 204 ? undefined : r.json();
  }

  async pair(code, deviceName) {
    const device = await this.json('POST', 'pair', { json: { code, deviceName } });
    this.token = device.deviceToken;
    return device.deviceId;
  }

  initProject(options) { return this.json('POST', 'projects/init', { json: options }); }
  autocompleteCatalog() { return this.json('GET', 'autocomplete/catalog'); }
  autocompleteSettings() { return this.json('GET', 'autocomplete/settings'); }
  updateAutocompleteSettings(changes, etag) {
    return this.json('PATCH', 'autocomplete/settings', {json: changes, headers: etag ? {'If-Match': etag} : {}});
  }
  autocompleteModels(override, signal) { return this.json('POST', 'autocomplete/models', {json: {override}, signal}); }
  testAutocomplete(override, signal) { return this.json('POST', 'autocomplete/test', {json: {override}, signal}); }
  predictAutocomplete(input, signal) { return this.json('POST', 'autocomplete/predict', {json: input, signal}); }
  autocompleteStats() { return this.json('GET', 'autocomplete/stats'); }
  recordAutocompleteEvent(event, chars = 0, roomId) {
    return this.json('POST', 'autocomplete/events', {json: {event, chars, roomId}});
  }
  resetAutocompleteStats() { return this.json('POST', 'autocomplete/stats/reset', {json: {}}); }
  files(id) { return 'projects/' + encodeURIComponent(id) + '/files'; }
  room(id) { return 'rooms/' + encodeURIComponent(id); }
  nativeProjects(id) { return this.json('GET', 'projects/'+encodeURIComponent(id)+'/native-projects'); }
  syncNativeProjects(id,vendor) { return this.json('POST', 'projects/'+encodeURIComponent(id)+'/native-projects/sync',{json:{vendor}}); }
  openCodexProject(id) { return this.json('POST','projects/'+encodeURIComponent(id)+'/native-projects/open',{json:{}}); }
  startRoom(id,options={}) { return this.json('POST', this.room(id)+'/start',{json:options}); }
  nativeMember(room,mid) { return this.json('GET',this.room(room)+'/members/'+encodeURIComponent(mid)+'/native'); }
  agentSettings(room,mid) { return this.json('GET',this.room(room)+'/members/'+encodeURIComponent(mid)+'/settings'); }
  updateAgentSettings(room,mid,changes,etag) {
    return this.json('PATCH',this.room(room)+'/members/'+encodeURIComponent(mid)+'/settings',{json:changes,headers:{'If-Match':etag}});
  }
  messages(room,query={}) { return this.json('GET',this.room(room)+'/messages',{query}); }
  rounds(room,query={}) { return this.json('GET',this.room(room)+'/rounds',{query}); }
  revealFile(projectId, path) { return this.json('POST',this.files(projectId)+'/reveal',{json:{path}}); }
  revealArtifact(roomId, artifactId) { return this.json('POST',this.room(roomId)+'/artifacts/'+encodeURIComponent(artifactId)+'/reveal',{json:{}}); }
  cancelTurn(roomId, memberId, turnKey) {
    if (typeof turnKey !== 'string' || !turnKey.length) throw new TypeError('A card turnKey is required');
    return this.json('POST',this.room(roomId)+'/members/'+encodeURIComponent(memberId)+'/cancel-turn',{json:{turnKey}});
  }
  roomSnapshot(room,options={}) {return this.json('GET',this.room(room),{query:{shape:'v2',...options}});}
  approvalsPage(room,query={}) {return this.json('GET',this.room(room)+'/approvals',{query});}
  minutesPage(room,query={}) {return this.json('GET',this.room(room)+'/minutes',{query:{limit:50,...query}});}
  seat(room, member) { return this.room(room) + '/members/' + encodeURIComponent(member); }
  diagnostics() { return this.json('GET', 'host/diagnostics'); }
  hostHealth() { return this.json('GET', 'host/health'); }
  hostSettings() { return this.json('GET', 'host/settings'); }
  setHostSettings(changes, etag) { return this.json('PATCH', 'host/settings', {json: changes, headers: {'If-Match': etag}}); }
  hostStorage() { return this.json('GET', 'host/storage'); }
  warm(room, memberIds) { return this.json('POST', this.room(room) + '/warm', {json: {memberIds}}); }
  turnContext(room, key) { return this.json('GET', this.room(room) + '/turns/' + encodeURIComponent(key) + '/context'); }
  steer(room, member, turnKey, text, clientMessageId) { return this.json('POST', this.seat(room, member) + '/steer', {json: {turnKey, text, clientMessageId}}); }
  attention(roomId) { return this.json('GET', 'attention', {query: {roomId}}); }
  plans(room) { return this.json('GET', this.room(room) + '/plans'); }
  resolvePlan(id, decision, comments, expectedVersion) { return this.json('POST', 'plans/' + encodeURIComponent(id) + '/resolve', {json: {decision, comments, expectedVersion}}); }
  startReview(room, review) { return this.json('POST', this.room(room) + '/reviews', {json: review}); }
  review(room, id) { return this.json('GET', this.room(room) + '/reviews/' + encodeURIComponent(id)); }
  postComment(room, artifact, comment) { return this.json('POST', this.room(room) + '/artifacts/' + encodeURIComponent(artifact) + '/comments', {json: comment}); }
  forwardComments(room, id, commentIds) { return this.json('POST', this.room(room) + '/reviews/' + encodeURIComponent(id) + '/forward', {json: {commentIds}}); }
  forkRoom(room, fromMessageId, name, clientRequestId) { return this.json('POST', this.room(room) + '/fork', {json: {fromMessageId, name, clientRequestId}}); }
  previewMerge(room, member) { return this.json('GET', this.seat(room, member) + '/merge'); }
  mergeWorktree(room, member, action = 'merge') { return this.json('POST', this.seat(room, member) + '/merge', {json: {action}}); }
  memory(room) { return this.json('GET', this.room(room) + '/memory'); }
  setMemory(room, markdown, etag) { return this.json('PUT', this.room(room) + '/memory', {json: {markdown}, headers: {'If-Match': etag}}); }
  usage(query = {}) { return this.json('GET', 'usage', {query}); }
  acpProfiles() { return this.json('GET', 'host/acp-profiles'); }
  automations() { return this.json('GET', 'automations'); }
  createAutomation(schedule) { return this.json('POST', 'automations', {json: schedule}); }
  approvalRules(room,member) {return this.json('GET',this.room(room)+'/members/'+encodeURIComponent(member)+'/approval-rules');}
  setApprovalRules(room,member,rules,etag) {return this.json('PUT',this.room(room)+'/members/'+encodeURIComponent(member)+'/approval-rules',{json:{rules},headers:{'If-Match':etag}});}
  resolveApproval(id,optionId,prefix) {return this.json('POST','approvals/'+encodeURIComponent(id)+'/resolve',{json:{optionId,prefix}});}
  answerQuestion(id,answers) {return this.json('POST','questions/'+encodeURIComponent(id)+'/answer',{json:{answers}});}
  hostDiagnostics() {return this.json('GET','host/diagnostics');}
  roundFlow(room,root,options={}) { return this.json('GET',this.room(room)+'/rounds/'+encodeURIComponent(root)+'/flow',{query:options}); }
  turnFiles(room,key,options={}) { return this.json('GET',this.processPath(room,key)+'/files',{query:options}); }
  turnFilePatch(room,key,id,options={}) { return this.json('GET',this.processPath(room,key)+'/files/'+encodeURIComponent(id),{query:options}); }
  roomView(room) { return this.json('GET',this.room(room)+'/view'); }
  updateRoomView(room,changes) { return this.json('PATCH',this.room(room)+'/view',{json:changes}); }
  searchRoom(room,q,options={}) { return this.json('GET',this.room(room)+'/search',{query:{...options,q}}); }
  verifyRoomWorkspaces(room) { return this.json('POST',this.room(room)+'/workspaces/verify',{json:{}}); }
  restorePastSession(room,member,sid,etag) {
    return this.json('POST',this.room(room)+'/members/'+encodeURIComponent(member)+'/past-sessions/'+encodeURIComponent(sid)+'/restore',{json:{},headers:{'If-Match':etag}});
  }
  modelOptions(vendor,model,refresh=false) {
    return this.json('GET','host/runtimes/'+encodeURIComponent(vendor)+'/models/'+encodeURIComponent(model)+'/options',{query:{refresh}});
  }
  messageParts(room,id,offset=0,limit=40) {
    return this.json('GET',this.room(room)+'/messages/'+encodeURIComponent(id)+'/parts',{query:{offset,limit}});
  }
  listFiles(id, path = '', offset = 0, limit = 100, type) {
    return this.json('GET', this.files(id), { query: {path, offset, limit, type} });
  }
  stat(id, path) { return this.json('GET', this.files(id) + '/entry', {query:{path}}); }
  /** 1.9 `files.search`：按名称或路径模糊搜索；q 为空时返回最近修改的文件。 */
  searchFiles(id, q = '', {path, type, limit = 50} = {}) {
    return this.json('GET', this.files(id) + '/search', {query: {q, path, type, limit}});
  }
  preview(id, path, options = {}) {
    return this.json('GET', this.files(id) + '/preview', {query:{path, ...options}});
  }
  saveText(id, path, text, etag, encoding) {
    return this.json('PUT', this.files(id) + '/text', {query:{path}, json:{text, encoding},
      headers: etag === undefined ? {'If-None-Match':'*'} : {'If-Match':etag}});
  }
  uploadFile(id, path, blob, etag, signal) {
    return this.json('PUT', this.files(id) + '/content', {query:{path}, bytes:blob, signal,
      headers: etag === undefined ? {'If-None-Match':'*'} : {'If-Match':etag}});
  }
  async viewUrl(viewLinkPath, query = {}) {
    const ticket = await this.json('POST', viewLinkPath, {query});
    return {url: this.url(ticket.url).href, expiresIn: ticket.expiresIn, etag: ticket.etag};
  }
  attach(roomId, name, blob, signal) {
    return this.json('POST', this.room(roomId) + '/attachments', {query:{name}, bytes:blob, signal});
  }
  send(roomId, request) {
    // Generate clientMessageId once at compose time and reuse it on a network retry.
    return this.json('POST', this.room(roomId) + '/messages', {json:request});
  }
  createMember(profile) { return this.json('POST','members',{json:profile}); }
  memberProfile(id) { return this.json('GET','members/'+encodeURIComponent(id)); }
  updateMember(id, changes, etag) { return this.json('PATCH','members/'+encodeURIComponent(id),{json:changes,headers:{'If-Match':etag}}); }
  inviteMember(room, invitation) { return this.json('POST',this.room(room)+'/members',{json:invitation}); }
  roomWorkspaces(room) { return this.json('GET',this.room(room)+'/workspaces'); }
  memberWorkspace(room, member) { return this.json('GET',this.room(room)+'/members/'+encodeURIComponent(member)+'/workspace'); }
  setMemberWorkspace(room, member, assignment, etag) {
    return this.json('PUT',this.room(room)+'/members/'+encodeURIComponent(member)+'/workspace',{json:assignment,headers:{'If-Match':etag}});
  }
  verifyMemberWorkspace(room, member) { return this.json('POST',this.room(room)+'/members/'+encodeURIComponent(member)+'/workspace/verify'); }
  processPath(room, key) { return this.room(room)+'/turns/'+encodeURIComponent(key)+'/process'; }
  processPanel(room,key) { return this.json('GET',this.processPath(room,key)); }
  processSteps(room,key,query={}) { return this.json('GET',this.processPath(room,key)+'/steps',{query}); }
  processDetail(room,key,id,query={}) { return this.json('GET',this.processPath(room,key)+'/steps/'+encodeURIComponent(id),{query}); }
  setProcessView(room,key,view) { return this.json('PATCH',this.processPath(room,key)+'/view',{json:view}); }
  async socket(lastAppliedCursor, messageEvents = "patch") {
    const { ticket } = await this.json('POST', 'stream/ticket');
    const url = this.url('stream', {ticket, cursor:lastAppliedCursor, messageEvents});
    url.protocol = url.protocol === 'https:' ? 'wss:' : 'ws:';
    return new WebSocket(url);
  }
}
