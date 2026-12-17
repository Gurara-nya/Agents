'use strict';

(() => {
  const KEY_HEADER = 'X-Agents-Settings-Key';
  const STORE = 'agentsHostSettingsKey';
  const checkUpdatesOnOpen = new URLSearchParams(location.search).get('check') === 'updates';
  const fragment = new URLSearchParams(location.hash.slice(1));
  if (fragment.get('key')) {
    sessionStorage.setItem(STORE, fragment.get('key'));
    history.replaceState(null, '', location.pathname);
  }
  const key = sessionStorage.getItem(STORE) || '';
  const $ = (id) => document.getElementById(id);
  const FIELDS = ['server', 'port', 'key', 'name', 'hostAlias'];
  const STATES = {
    off: '未开启',
    connecting: '正在连接',
    online: '已连接',
    retrying: '等待重试',
    failed: '连接失败',
  };
  let dirty = false;
  let stopped = false;
  let pairDeadline = 0;
  let pairTimer = null;

  class ApiFailure extends Error {
    constructor(message, status, field) {
      super(message);
      this.status = status;
      this.field = field;
    }
  }

  async function api(method, path, body, binary = false) {
    let res;
    try {
      res = await fetch('/host-settings/api/' + path, {
        method,
        cache: 'no-store',
        headers: { [KEY_HEADER]: key, ...(body ? { 'Content-Type': 'application/json' } : {}) },
        body: body ? JSON.stringify(body) : undefined,
      });
    } catch (_) {
      throw new ApiFailure('连不上主机。请确认 AgentsHost 服务正在运行，再刷新本页。', 0);
    }
    if (binary && res.ok) return res.blob();
    let data = null;
    try {
      data = await res.json();
    } catch (_) {
      data = null;
    }
    if (!res.ok) {
      const field = data && data.details ? data.details.field : undefined;
      throw new ApiFailure((data && data.error) || `主机返回 HTTP ${res.status}`, res.status, field);
    }
    return data;
  }

  function banner(text) {
    const el = $('banner');
    el.textContent = text || '';
    el.hidden = !text;
  }

  let toastTimer = null;
  function toast(text) {
    let el = document.querySelector('.toast');
    if (!el) {
      el = document.createElement('div');
      el.className = 'toast';
      document.body.appendChild(el);
    }
    el.textContent = text;
    el.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.remove('show'), 1800);
  }

  function result(text, kind) {
    const el = $('formResult');
    el.textContent = text || '';
    el.className = 'result' + (kind ? ' ' + kind : '');
  }

  function fmtTime(iso) {
    if (!iso) return '';
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return iso;
    const pad = (n) => String(n).padStart(2, '0');
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
  }

  function setText(id, text) {
    const el = $(id);
    if (el.textContent !== text) el.textContent = text;
  }

  function fail(error) {
    if (error.status === 401) {
      stopped = true;
      banner(error.message);
    } else if (error.status === 0) {
      banner(error.message);
    }
    return error;
  }

  async function checkHostUpdates() {
    const button = $('hostUpdateBtn');
    if (button.disabled) return;
    const status = $('hostUpdateResult');
    const link = $('hostUpdateLink');
    button.disabled = true;
    link.hidden = true;
    link.onclick = null;
    status.hidden = false;
    status.className = 'status';
    status.textContent = '正在检查主机版本…';
    try {
      const data = await api('POST', 'updates/check', {});
      const available = data.status === 'available';
      const source = data.source === 'relay' ? '转发服务器' : 'GitHub';
      const summary = available
        ? `主机可从 ${data.currentVersion} 更新到 ${data.latestVersion}。`
        : `当前主机 ${data.currentVersion}，${source} 提供的版本为 ${data.latestVersion}。`;
      status.textContent = [summary, available ? `${source} 提供的安装包为 ${data.packageName}。` : '当前来源没有更高版本。', data.sourceNote]
        .filter(Boolean).join(' ');
      status.className = 'status ok';
      if (available) {
        link.textContent = data.packageName.endsWith('.deb') ? '下载更新（Ubuntu DEB）' : '下载更新（Windows MSI）';
        link.onclick = async () => {
          button.disabled = link.disabled = true;
          status.textContent = '正在下载并核对 SHA-256…';
          status.className = 'status';
          try {
            const blob = await api('POST', 'updates/download', { packageName: data.packageName }, true);
            const file = document.createElement('a');
            file.download = data.packageName;
            file.href = URL.createObjectURL(blob);
            file.click();
            setTimeout(() => URL.revokeObjectURL(file.href), 60000);
            status.textContent = data.packageName + ' 已校验，浏览器正在保存。';
            status.className = 'status ok';
          } catch (error) {
            status.textContent = fail(error).message;
            status.className = 'status bad';
          } finally {
            button.disabled = link.disabled = false;
          }
        };
        link.hidden = false;
      }
    } catch (e) {
      status.textContent = fail(e).message;
      status.className = 'status bad';
    } finally {
      button.disabled = false;
    }
  }

  function renderStatus(relay) {
    const status = relay.status;
    const pill = $('statusPill');
    pill.dataset.state = status.state === 'online' ? 'connected' : status.state;
    pill.textContent = STATES[status.state] || status.state;
    const line = $('statusText');
    let text = status.state === 'off' ? '' : status.message || '';
    if (status.state === 'retrying' && status.retryIn != null) text += `（${status.retryIn} 秒后重试）`;
    if (status.state === 'online') {
      if (status.connectedAt) text += ` · 自 ${fmtTime(status.connectedAt)}`;
      if (status.active) text += ` · ${status.active} 个客户端连接`;
    }
    line.textContent = text;
    line.className =
      'status ' + ({ online: 'ok', failed: 'bad', retrying: 'warn', connecting: 'warn' }[status.state] || '');
  }

  function renderForm(relay) {
    $('name').placeholder = `默认用电脑名：${relay.defaultName}`;
    if (dirty) return;
    const settings = relay.settings;
    $('enabled').checked = !!settings.enabled;
    for (const name of FIELDS) {
      const input = $(name);
      const value = settings[name] == null ? '' : String(settings[name]);
      if (input.value !== value) input.value = value;
      input.classList.remove('invalid');
    }
  }

  function renderAddresses(list) {
    const ul = $('addresses');
    ul.replaceChildren(
      ...list.map((a) => {
        const li = document.createElement('li');
        const label = document.createElement('span');
        label.className = 'label';
        label.textContent = a.label;
        const code = document.createElement('code');
        code.textContent = a.url;
        const copy = document.createElement('button');
        copy.type = 'button';
        copy.className = 'link';
        copy.textContent = '复制';
        copy.addEventListener('click', () => copyText(a.url));
        li.append(label, code, copy);
        if (a.note) {
          const note = document.createElement('span');
          note.className = 'note';
          note.textContent = a.note;
          li.append(note);
        }
        return li;
      }),
    );
  }

  function renderDevices(devices) {
    const ul = $('devices');
    if (!devices.length) {
      const li = document.createElement('li');
      li.className = 'empty';
      li.textContent = '还没有配对的设备。';
      ul.replaceChildren(li);
      return;
    }
    ul.replaceChildren(
      ...devices.map((d) => {
        const li = document.createElement('li');
        const info = document.createElement('div');
        const name = document.createElement('div');
        name.textContent = d.name || '未命名设备';
        const meta = document.createElement('div');
        meta.className = 'meta';
        meta.textContent = `配对于 ${fmtTime(d.pairedAt)} · ${d.id}`;
        info.append(name, meta);
        const remove = document.createElement('button');
        remove.type = 'button';
        remove.className = 'danger';
        remove.textContent = '移除';
        remove.addEventListener('click', async () => {
          if (!confirm(`移除「${d.name || d.id}」？它要重新输入配对码才能再连接这台主机。`)) return;
          remove.disabled = true;
          try {
            await api('DELETE', 'devices/' + encodeURIComponent(d.id));
            toast('已移除');
            await refresh();
          } catch (e) {
            remove.disabled = false;
            alert(fail(e).message);
          }
        });
        li.append(info, remove);
        return li;
      }),
    );
  }

  function render(s) {
    banner('');
    const host = s.host;
    setText('hostLine', `${host.name} · AgentsHost ${host.version} · 端口 ${host.port}`);
    setText('localUrl', `http://127.0.0.1:${host.port}`);
    setText('dataDir', host.dataDir || '（未保存到磁盘）');
    renderAddresses(host.addresses || []);
    renderDevices(s.devices || []);
    const relay = s.relay;
    $('relayCard').hidden = !relay;
    if (!relay) return;
    renderStatus(relay);
    renderForm(relay);
    const fp = relay.settings.fingerprint;
    setText('fingerprint', fp || '（还没连上过，第一次连上时记住）');
    $('forgetFp').hidden = !fp;
    setText('hostId', relay.hostId);
    $('fpHint').classList.toggle('warn', !!relay.status.pinnedNow);
  }

  async function refresh() {
    if (stopped) return;
    try {
      render(await api('GET', 'state'));
    } catch (e) {
      fail(e);
    }
  }

  function formValues() {
    const out = { enabled: $('enabled').checked };
    for (const name of FIELDS) {
      const raw = $(name).value.trim();
      out[name] = name === 'port' ? (raw === '' ? 18900 : Number(raw)) : raw;
    }
    return out;
  }

  async function save(message) {
    for (const name of FIELDS) $(name).classList.remove('invalid');
    $('saveBtn').disabled = true;
    result('正在保存…');
    try {
      const next = await api('PUT', 'relay', formValues());
      dirty = false;
      render(next);
      result(message || '已保存', 'ok');
      return true;
    } catch (e) {
      fail(e);
      if (e.field && $(e.field)) {
        $(e.field).classList.add('invalid');
        $(e.field).focus();
      }
      result(e.message, 'bad');
      return false;
    } finally {
      $('saveBtn').disabled = false;
    }
  }

  async function copyText(text) {
    try {
      await navigator.clipboard.writeText(text);
    } catch (_) {
      const area = document.createElement('textarea');
      area.value = text;
      document.body.appendChild(area);
      area.select();
      document.execCommand('copy');
      area.remove();
    }
    toast('已复制');
  }

  function tickPair() {
    const left = Math.max(0, Math.round((pairDeadline - Date.now()) / 1000));
    if (left <= 0) {
      setText('pairExpire', '已失效，请重新获取');
      $('pairCode').style.opacity = '0.35';
      clearInterval(pairTimer);
      return;
    }
    setText('pairExpire', `${Math.floor(left / 60)}:${String(left % 60).padStart(2, '0')} 后失效`);
  }

  $('relayForm').addEventListener('input', (event) => {
    if (event.target.id !== 'enabled') dirty = true;
  });
  $('relayForm').addEventListener('submit', (event) => {
    event.preventDefault();
    save($('enabled').checked ? '已保存，正在连接转发服务器…' : '已保存');
  });
  $('enabled').addEventListener('change', async () => {
    const on = $('enabled').checked;
    const ok = await save(on ? '已开启，正在连接转发服务器…' : '已关闭转发');
    if (!ok) $('enabled').checked = !on;
  });
  $('toggleKey').addEventListener('click', () => {
    const input = $('key');
    const show = input.type === 'password';
    input.type = show ? 'text' : 'password';
    $('toggleKey').textContent = show ? '隐藏' : '显示';
  });
  $('checkBtn').addEventListener('click', async () => {
    $('checkBtn').disabled = true;
    result(dirty ? '先保存再测试（正在用已保存的设置测试）…' : '正在访问转发服务器…');
    try {
      const r = await api('POST', 'relay/check');
      result(r.message, r.ok ? 'ok' : 'bad');
    } catch (e) {
      result(fail(e).message, 'bad');
    } finally {
      $('checkBtn').disabled = false;
    }
  });
  $('forgetFp').addEventListener('click', async () => {
    if (!confirm('只有在转发服务器重装过、换了证书时才需要重新核对。之后第一次连上的服务器证书会被记住，请再和服务器上显示的指纹核对。继续？')) return;
    try {
      render(await api('POST', 'relay/forget-fingerprint'));
      toast('下次连接时重新记住证书');
    } catch (e) {
      alert(fail(e).message);
    }
  });
  $('copyPrompt').addEventListener('click', async () => {
    try {
      const r = await api('GET', 'relay/prompt');
      setText('scriptHash', `agents_relay.py 的 SHA-256：${r.sha256.slice(0, 16)}…`);
      await copyText(r.prompt);
    } catch (e) {
      alert(fail(e).message);
    }
  });
  $('downloadScript').addEventListener('click', async () => {
    try {
      const r = await api('GET', 'relay/prompt');
      const blob = new Blob([r.script], { type: 'text/x-python' });
      const link = document.createElement('a');
      link.href = URL.createObjectURL(blob);
      link.download = 'agents_relay.py';
      document.body.appendChild(link);
      link.click();
      link.remove();
      setTimeout(() => URL.revokeObjectURL(link.href), 5000);
      setText('scriptHash', `SHA-256：${r.sha256}`);
    } catch (e) {
      alert(fail(e).message);
    }
  });
  $('hostUpdateBtn').addEventListener('click', checkHostUpdates);
  $('pairBtn').addEventListener('click', async () => {
    $('pairBtn').disabled = true;
    try {
      const r = await api('POST', 'pair');
      $('pairBox').hidden = false;
      $('pairCode').style.opacity = '1';
      setText('pairCode', r.code.replace(/^(\d{3})(\d{3})$/, '$1 $2'));
      renderAddresses(r.addresses || []);
      pairDeadline = Date.now() + r.expiresIn * 1000;
      clearInterval(pairTimer);
      pairTimer = setInterval(tickPair, 1000);
      tickPair();
      $('pairBtn').textContent = '换一个配对码';
    } catch (e) {
      alert(fail(e).message);
    } finally {
      $('pairBtn').disabled = false;
    }
  });
  document.addEventListener('click', (event) => {
    const target = event.target.closest('[data-copy]');
    if (!target) return;
    const source = $(target.dataset.copy);
    if (source) copyText(source.textContent.trim());
  });
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden) refresh();
  });

  if (!key) {
    stopped = true;
    banner('请使用本机生成的设置页地址。Ubuntu 上运行 agents-host settings，Windows 上打开托盘菜单中的「主机设置」。');
  } else {
    refresh();
    if (checkUpdatesOnOpen) {
      $('hostUpdateBtn').focus();
      checkHostUpdates();
    }
    setInterval(() => {
      if (!document.hidden) refresh();
    }, 2500);
  }
})();
