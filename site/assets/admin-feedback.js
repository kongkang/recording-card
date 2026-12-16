(function () {
  'use strict';

  var STATUS_LABEL = {
    'new': '待处理',
    'triaging': '排查中',
    'resolved': '已解决',
    'closed': '已关闭'
  };

  var TYPE_LABEL = {
    'bug': 'Bug 反馈',
    'feature': '新需求'
  };

  var TRIGGER_LABEL = {
    'shake': '摇一摇触发',
    'settings': '设置入口'
  };

  var KIND_LABEL = {
    'voice_audio': '需求语音原声',
    'raw_audio': '原始录音音频',
    'raw_transcript': '原始转写与分段',
    'raw_meta': '原始录音元数据'
  };

  var state = {
    items: [],
    selectedId: null,
    selectedItem: null,
    principal: null
  };

  function el(id) {
    return document.getElementById(id);
  }

  function formatTime(unixSec) {
    if (!unixSec) return '—';
    var d = new Date(unixSec * 1000);
    var pad = function (n) { return n < 10 ? '0' + n : '' + n; };
    return d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()) +
      ' ' + pad(d.getHours()) + ':' + pad(d.getMinutes());
  }

  function formatBytes(bytes) {
    var n = Number(bytes || 0);
    if (n < 1024) return n + ' B';
    if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB';
    return (n / (1024 * 1024)).toFixed(2) + ' MB';
  }

  function setMsg(text, isOk) {
    var node = el('login-msg');
    if (!node) return;
    node.textContent = text || '';
    node.className = isOk ? 'msg-line ok' : 'msg-line';
  }

  function apiFetch(url, opts) {
    var options = Object.assign({ credentials: 'same-origin' }, opts || {});
    return fetch(url, options).then(function (resp) {
      return resp.json().catch(function () { return {}; }).then(function (data) {
        return { status: resp.status, ok: resp.ok, data: data };
      });
    });
  }

  function showLogin() {
    el('login-view').hidden = false;
    el('dashboard-view').hidden = true;
    el('btn-refresh').hidden = true;
    el('btn-logout').hidden = true;
    el('admin-principal').hidden = true;
  }

  function showDashboard(principal) {
    state.principal = principal;
    el('login-view').hidden = true;
    el('dashboard-view').hidden = false;
    el('btn-refresh').hidden = false;
    el('btn-logout').hidden = false;
    el('admin-principal').hidden = false;
    el('admin-principal').textContent = '管理员：' + (principal || '');
    loadItems();
  }

  function checkSession() {
    apiFetch('/api/feedback/admin/me').then(function (res) {
      if (res.ok && res.data && res.data.ok) {
        showDashboard(res.data.principal);
      } else {
        showLogin();
      }
    }).catch(function () {
      showLogin();
    });
  }

  function loadItems() {
    var params = new URLSearchParams();
    var t = el('filter-type').value;
    var s = el('filter-status').value;
    var q = el('filter-query').value.trim();
    if (t) params.set('type', t);
    if (s) params.set('status', s);
    if (q) params.set('q', q);
    params.set('limit', '80');

    apiFetch('/api/feedback/admin/items?' + params.toString()).then(function (res) {
      if (res.status === 401) {
        showLogin();
        return;
      }
      if (!res.ok || !res.data.ok) return;
      var stats = res.data.stats || {};
      el('stat-all').textContent = String(stats.all || 0);
      el('stat-bug').textContent = String(stats.bug || 0);
      el('stat-feature').textContent = String(stats.feature || 0);
      el('stat-new').textContent = String(stats['new'] || 0);

      state.items = res.data.items || [];
      renderList();
      if (state.selectedId) {
        var stillExists = state.items.some(function (it) { return it.id === state.selectedId; });
        if (stillExists) {
          selectItem(state.selectedId);
        } else {
          state.selectedId = null;
          renderEmptyDetail();
        }
      } else if (state.items.length > 0) {
        selectItem(state.items[0].id);
      } else {
        renderEmptyDetail();
      }
    });
  }

  function renderEmptyDetail() {
    var container = el('feedback-detail');
    container.textContent = '';
    var empty = document.createElement('div');
    empty.className = 'empty-state';
    empty.textContent = '暂无符合条件的反馈';
    container.appendChild(empty);
  }

  function makeBadge(text, cls) {
    var span = document.createElement('span');
    span.className = 'badge' + (cls ? ' ' + cls : '');
    span.textContent = text;
    return span;
  }

  function renderList() {
    var listEl = el('feedback-list');
    listEl.textContent = '';
    if (!state.items.length) {
      var empty = document.createElement('div');
      empty.className = 'empty-state';
      empty.textContent = '暂无反馈记录';
      listEl.appendChild(empty);
      return;
    }

    state.items.forEach(function (item) {
      var row = document.createElement('div');
      row.className = 'fb-row' + (item.id === state.selectedId ? ' active' : '');
      row.addEventListener('click', function () {
        selectItem(item.id);
      });

      var top = document.createElement('div');
      top.className = 'fb-row-top';
      var badges = document.createElement('div');
      badges.className = 'badges';
      badges.appendChild(makeBadge(TYPE_LABEL[item.type] || item.type, item.type === 'bug' ? 'badge-bug' : 'badge-feature'));
      badges.appendChild(makeBadge(STATUS_LABEL[item.status] || item.status, item.status === 'new' ? 'badge-new' : (item.status === 'resolved' ? 'badge-resolved' : '')));
      if (item.has_voice_audio) {
        badges.appendChild(makeBadge('含语音'));
      }
      if (item.raw_data_count > 0) {
        badges.appendChild(makeBadge('原始数据×' + item.raw_data_count));
      }

      var timeEl = document.createElement('span');
      timeEl.className = 'fb-time';
      timeEl.textContent = formatTime(item.created_at);
      top.appendChild(badges);
      top.appendChild(timeEl);

      var title = document.createElement('div');
      title.className = 'fb-title';
      title.textContent = item.title || '(无标题)';

      var meta = document.createElement('div');
      meta.className = 'fb-meta';
      var plat = [item.platform, item.app_version].filter(Boolean).join(' ');
      meta.textContent = [
        TRIGGER_LABEL[item.trigger_source] || item.trigger_source,
        plat || '未知平台',
        item.contact || item.user_account || '匿名用户',
        item.logs_bytes > 0 ? '日志 ' + formatBytes(item.logs_bytes) : ''
      ].filter(Boolean).join(' · ');

      row.appendChild(top);
      row.appendChild(title);
      row.appendChild(meta);
      listEl.appendChild(row);
    });
  }

  function selectItem(feedbackId) {
    state.selectedId = feedbackId;
    renderList();
    apiFetch('/api/feedback/admin/items/' + encodeURIComponent(feedbackId)).then(function (res) {
      if (res.status === 401) {
        showLogin();
        return;
      }
      if (!res.ok || !res.data.ok) return;
      state.selectedItem = res.data.item;
      renderDetail(res.data.item);
    });
  }

  function addMetaCell(grid, key, val) {
    var cell = document.createElement('div');
    var k = document.createElement('div');
    k.className = 'meta-k';
    k.textContent = key;
    var v = document.createElement('div');
    v.className = 'meta-v';
    v.textContent = val || '—';
    cell.appendChild(k);
    cell.appendChild(v);
    grid.appendChild(cell);
  }

  function renderDetail(item) {
    var box = el('feedback-detail');
    box.textContent = '';

    var header = document.createElement('div');
    header.className = 'det-header';
    var left = document.createElement('div');
    var badges = document.createElement('div');
    badges.className = 'badges';
    badges.appendChild(makeBadge(TYPE_LABEL[item.type] || item.type, item.type === 'bug' ? 'badge-bug' : 'badge-feature'));
    badges.appendChild(makeBadge(STATUS_LABEL[item.status] || item.status, item.status === 'new' ? 'badge-new' : (item.status === 'resolved' ? 'badge-resolved' : '')));
    badges.appendChild(makeBadge(TRIGGER_LABEL[item.trigger_source] || item.trigger_source));
    var title = document.createElement('div');
    title.className = 'det-title';
    title.textContent = item.title || '(无标题)';
    var idLine = document.createElement('div');
    idLine.className = 'det-id';
    idLine.textContent = item.id + ' · 提交于 ' + formatTime(item.created_at);
    left.appendChild(badges);
    left.appendChild(title);
    left.appendChild(idLine);
    header.appendChild(left);
    box.appendChild(header);

    var grid = document.createElement('div');
    grid.className = 'meta-grid';
    addMetaCell(grid, '平台与版本', [item.platform, item.app_version].filter(Boolean).join(' '));
    addMetaCell(grid, '系统与设备', [item.device_model, item.os_version].filter(Boolean).join(' · '));
    addMetaCell(grid, '联系 / 账号', [item.contact, item.user_account].filter(Boolean).join(' / '));
    addMetaCell(grid, '外设 / 硬件状态', item.hardware_info || '未连接外设');
    addMetaCell(grid, '日志大小', item.logs_bytes > 0 ? formatBytes(item.logs_bytes) : '未附带');
    addMetaCell(grid, '语音 / 原始数据', (item.has_voice_audio ? '语音 ' + Math.round((item.voice_duration_ms || 0) / 1000) + 's' : '无语音') + ' · 原始数据 ' + (item.raw_data_count || 0) + ' 个');
    box.appendChild(grid);

    if (item.description) {
      var descSec = document.createElement('div');
      descSec.className = 'sec-block';
      var dh = document.createElement('div');
      dh.className = 'sec-head';
      var dh3 = document.createElement('h3');
      dh3.textContent = item.type === 'bug' ? '问题描述' : '需求说明';
      dh.appendChild(dh3);
      var dBox = document.createElement('div');
      dBox.className = 'text-box';
      dBox.textContent = item.description;
      descSec.appendChild(dh);
      descSec.appendChild(dBox);
      box.appendChild(descSec);
    }

    if (item.transcript) {
      var trSec = document.createElement('div');
      trSec.className = 'sec-block';
      var th = document.createElement('div');
      th.className = 'sec-head';
      var th3 = document.createElement('h3');
      th3.textContent = '语音转写原文';
      th.appendChild(th3);
      var tBox = document.createElement('div');
      tBox.className = 'text-box';
      tBox.textContent = item.transcript;
      trSec.appendChild(th);
      trSec.appendChild(tBox);
      box.appendChild(trSec);
    }

    var atts = item.attachments || [];
    if (atts.length > 0) {
      var attSec = document.createElement('div');
      attSec.className = 'sec-block';
      var ah = document.createElement('div');
      ah.className = 'sec-head';
      var ah3 = document.createElement('h3');
      ah3.textContent = '附件与用户勾选的原始数据（' + atts.length + '）';
      ah.appendChild(ah3);
      attSec.appendChild(ah);

      var attList = document.createElement('div');
      attList.className = 'att-list';
      atts.forEach(function (att) {
        var card = document.createElement('div');
        card.className = 'att-card';

        var top = document.createElement('div');
        top.className = 'att-top';
        var info = document.createElement('div');
        var nameEl = document.createElement('div');
        nameEl.className = 'att-name';
        nameEl.textContent = (KIND_LABEL[att.kind] || att.kind) + ' · ' + att.filename;
        var subEl = document.createElement('div');
        subEl.className = 'att-sub';
        subEl.textContent = formatBytes(att.size_bytes) + ' · ' + att.mime_type;
        info.appendChild(nameEl);
        info.appendChild(subEl);

        var actions = document.createElement('div');
        actions.className = 'badges';
        var rawUrl = '/api/feedback/admin/attachments/' + encodeURIComponent(att.id);
        var dlLink = document.createElement('a');
        dlLink.className = 'btn btn-ghost btn-sm';
        dlLink.href = rawUrl + '?download=1';
        dlLink.textContent = '下载';
        actions.appendChild(dlLink);

        if (att.mime_type && (att.mime_type.indexOf('text/') === 0 || att.mime_type.indexOf('application/json') === 0)) {
          var prevBtn = document.createElement('button');
          prevBtn.type = 'button';
          prevBtn.className = 'btn btn-ghost btn-sm';
          prevBtn.textContent = '预览内容';
          var previewPre = document.createElement('pre');
          previewPre.className = 'text-box';
          previewPre.style.marginTop = '8px';
          previewPre.style.maxHeight = '240px';
          previewPre.style.overflow = 'auto';
          previewPre.hidden = true;
          prevBtn.addEventListener('click', function () {
            if (!previewPre.hidden) {
              previewPre.hidden = true;
              prevBtn.textContent = '预览内容';
              return;
            }
            previewPre.hidden = false;
            previewPre.textContent = '加载中…';
            prevBtn.textContent = '收起';
            fetch(rawUrl, { credentials: 'same-origin' })
              .then(function (r) { return r.text(); })
              .then(function (txt) { previewPre.textContent = txt.slice(0, 40000); })
              .catch(function () { previewPre.textContent = '加载失败'; });
          });
          actions.appendChild(prevBtn);
          top.appendChild(info);
          top.appendChild(actions);
          card.appendChild(top);
          card.appendChild(previewPre);
        } else {
          top.appendChild(info);
          top.appendChild(actions);
          card.appendChild(top);
        }

        if (att.mime_type && att.mime_type.indexOf('audio/') === 0) {
          var audio = document.createElement('audio');
          audio.controls = true;
          audio.preload = 'none';
          audio.src = rawUrl;
          card.appendChild(audio);
        }

        attList.appendChild(card);
      });
      attSec.appendChild(attList);
      box.appendChild(attSec);
    }

    if (item.logs_text) {
      var logSec = document.createElement('div');
      logSec.className = 'sec-block';
      var lh = document.createElement('div');
      lh.className = 'sec-head';
      var lh3 = document.createElement('h3');
      lh3.textContent = '运行与报错日志（' + formatBytes(item.logs_bytes) + '）';
      var logBtns = document.createElement('div');
      logBtns.className = 'badges';

      var copyBtn = document.createElement('button');
      copyBtn.type = 'button';
      copyBtn.className = 'btn btn-ghost btn-sm';
      copyBtn.textContent = '复制日志';
      copyBtn.addEventListener('click', function () {
        if (navigator.clipboard) {
          navigator.clipboard.writeText(item.logs_text).then(function () {
            copyBtn.textContent = '已复制';
            setTimeout(function () { copyBtn.textContent = '复制日志'; }, 1500);
          });
        }
      });

      var dlLogBtn = document.createElement('button');
      dlLogBtn.type = 'button';
      dlLogBtn.className = 'btn btn-ghost btn-sm';
      dlLogBtn.textContent = '下载 .log';
      dlLogBtn.addEventListener('click', function () {
        var blob = new Blob([item.logs_text], { type: 'text/plain;charset=utf-8' });
        var u = URL.createObjectURL(blob);
        var a = document.createElement('a');
        a.href = u;
        a.download = item.id + '.log';
        a.click();
        setTimeout(function () { URL.revokeObjectURL(u); }, 1000);
      });

      logBtns.appendChild(copyBtn);
      logBtns.appendChild(dlLogBtn);
      lh.appendChild(lh3);
      lh.appendChild(logBtns);

      var logPre = document.createElement('pre');
      logPre.className = 'log-box';
      logPre.textContent = item.logs_text;

      logSec.appendChild(lh);
      logSec.appendChild(logPre);
      box.appendChild(logSec);
    }

    var triage = document.createElement('div');
    triage.className = 'triage-box';
    var sel = document.createElement('select');
    ['new', 'triaging', 'resolved', 'closed'].forEach(function (stKey) {
      var opt = document.createElement('option');
      opt.value = stKey;
      opt.textContent = STATUS_LABEL[stKey];
      if (item.status === stKey) opt.selected = true;
      sel.appendChild(opt);
    });
    var noteInput = document.createElement('input');
    noteInput.className = 'input';
    noteInput.type = 'text';
    noteInput.placeholder = '填写跟进备注或修复版本…';
    noteInput.value = item.admin_note || '';
    var saveBtn = document.createElement('button');
    saveBtn.type = 'button';
    saveBtn.className = 'btn';
    saveBtn.textContent = '保存处理状态';
    saveBtn.addEventListener('click', function () {
      saveBtn.disabled = true;
      apiFetch('/api/feedback/admin/items/' + encodeURIComponent(item.id) + '/update', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ status: sel.value, adminNote: noteInput.value })
      }).then(function (res) {
        saveBtn.disabled = false;
        if (res.ok && res.data.ok) {
          saveBtn.textContent = '已保存';
          setTimeout(function () { saveBtn.textContent = '保存处理状态'; }, 1500);
          loadItems();
        }
      }).catch(function () {
        saveBtn.disabled = false;
      });
    });

    triage.appendChild(sel);
    triage.appendChild(noteInput);
    triage.appendChild(saveBtn);
    box.appendChild(triage);
  }

  function bindEvents() {
    el('tab-otp').addEventListener('click', function () {
      el('tab-otp').classList.add('active');
      el('tab-token').classList.remove('active');
      el('form-otp').hidden = false;
      el('form-token').hidden = true;
      setMsg('');
    });

    el('tab-token').addEventListener('click', function () {
      el('tab-token').classList.add('active');
      el('tab-otp').classList.remove('active');
      el('form-token').hidden = false;
      el('form-otp').hidden = true;
      setMsg('');
    });

    el('btn-send-otp').addEventListener('click', function () {
      var email = el('otp-email').value.trim();
      if (!email) {
        setMsg('请先输入管理员邮箱');
        return;
      }
      el('btn-send-otp').disabled = true;
      apiFetch('/api/feedback/admin/request-otp', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ email: email })
      }).then(function (res) {
        el('btn-send-otp').disabled = false;
        if (res.ok && res.data.ok) {
          setMsg('验证码已发送，请查收邮箱', true);
        } else {
          setMsg((res.data && res.data.message) || '发送失败');
        }
      }).catch(function () {
        el('btn-send-otp').disabled = false;
        setMsg('网络异常，请重试');
      });
    });

    el('form-otp').addEventListener('submit', function (e) {
      e.preventDefault();
      var email = el('otp-email').value.trim();
      var code = el('otp-code').value.trim();
      apiFetch('/api/feedback/admin/verify-otp', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ email: email, code: code })
      }).then(function (res) {
        if (res.ok && res.data.ok) {
          setMsg('');
          showDashboard(res.data.principal);
        } else {
          setMsg((res.data && res.data.message) || '登录失败');
        }
      });
    });

    el('form-token').addEventListener('submit', function (e) {
      e.preventDefault();
      var token = el('admin-token').value.trim();
      apiFetch('/api/feedback/admin/login', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ token: token })
      }).then(function (res) {
        if (res.ok && res.data.ok) {
          setMsg('');
          showDashboard(res.data.principal);
        } else {
          setMsg((res.data && res.data.message) || '口令不正确');
        }
      });
    });

    el('btn-logout').addEventListener('click', function () {
      apiFetch('/api/feedback/admin/logout', { method: 'POST' }).then(function () {
        state.selectedId = null;
        showLogin();
      });
    });

    el('btn-refresh').addEventListener('click', loadItems);
    el('btn-search').addEventListener('click', loadItems);
    el('filter-type').addEventListener('change', loadItems);
    el('filter-status').addEventListener('change', loadItems);
    el('filter-query').addEventListener('keydown', function (e) {
      if (e.key === 'Enter') loadItems();
    });
  }

  bindEvents();
  checkSession();
})();
