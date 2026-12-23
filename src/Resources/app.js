(() => {
  'use strict';

  const $ = (sel) => document.querySelector(sel);
  const $$ = (sel) => Array.from(document.querySelectorAll(sel));
  const call = (action, args, onStream) => window.__brew.call(action, args, onStream);

  const state = {
    packages: [],
    clusters: [],
    overview: {},
    pip: { envs: [], current: null, packages: [], loaded: false, checking: false, sort: { key: 'size', dir: 'desc' } },
    npm: { overview: null, data: [], loaded: false, tab: 'npx', npxSort: { key: 'size', dir: 'desc' }, dataSort: { key: 'size', dir: 'desc' } },
    apps: { list: [], loaded: false, checking: false, hasMas: false, sort: { key: 'size', dir: 'desc' } },
    clean: { items: [], selected: new Set(), expanded: new Set(), appExpanded: new Set(), children: {}, childSelected: {}, cat: 'all', dlType: 'all', storageMode: 'quarantine', loaded: false, sort: { key: 'size', dir: 'desc' }, brewSkipped: [], git: { repos: [], selected: new Set(), range: 'all', loaded: false, defaultFolders: [], customFolders: [], totalGitSize: 0, scanDurationMs: 0 } },
    docker: { overview: null, loaded: false, tab: 'images', imgSort: { key: 'size', dir: 'desc' }, ctrSort: { key: 'size', dir: 'desc' }, volSort: { key: 'size', dir: 'desc' } },
    memory: { snapshot: null, loaded: false, mode: 'apps', filter: 'all', sort: { key: 'mem', dir: 'desc' }, expanded: new Set(), selected: new Set(), history: [], paused: false, timer: null, loading: false },
    filter: 'all',
    query: '',
    sort: { key: 'size', dir: 'desc' },
    view: 'list',
    selected: new Set(),
    current: null,
    busy: false,
  };

  /* ---------------- 工具 ---------------- */

  function esc(value) {
    return String(value == null ? '' : value)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function fmtBytes(n) {
    if (n == null || n < 0) return '—';
    if (n === 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    let value = n;
    let i = 0;
    while (value >= 1024 && i < units.length - 1) {
      value /= 1024;
      i += 1;
    }
    const digits = value >= 100 ? 0 : value >= 10 ? 1 : 2;
    return `${value.toFixed(digits)} ${units[i]}`;
  }

  function fmtDate(ts) {
    if (!ts) return '—';
    const date = new Date(ts * 1000);
    if (Number.isNaN(date.getTime())) return '—';
    const days = (Date.now() - date.getTime()) / 86400000;
    if (days < 1) return '今天';
    if (days < 2) return '昨天';
    if (days < 30) return `${Math.floor(days)} 天前`;
    const pad = (v) => String(v).padStart(2, '0');
    return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}`;
  }

  function sizeMethodLabel(m) {
    switch (m) {
      case 'pkgutil': return 'pkg 收据 · 精确';
      case 'artifacts': return '含应用本体';
      case 'caskroom': return '仅安装源';
      case 'cellar': return 'Cellar 完整目录';
      default: return '—';
    }
  }

  function toast(message) {
    const root = $('#toast-root');
    const el = document.createElement('div');
    el.className = 'toast';
    el.textContent = message;
    root.appendChild(el);
    setTimeout(() => {
      el.style.opacity = '0';
      el.style.transition = 'opacity .2s ease';
      setTimeout(() => el.remove(), 220);
    }, 2200);
  }

  function setStatus(text, mode) {
    $('#status-text').textContent = text;
    const dot = $('#status-dot');
    dot.className = 'status-dot' + (mode ? ` ${mode}` : '');
  }

  // 有界环形日志缓冲（上限 1000 行 + rAF 合帧渲染，防高频刷屏撑爆 WebContent）
  function createBoundedLogAppender(logView, maxLines = 1000) {
    const queue = [];
    let rafId = 0;
    const bufObj = {
      clear() {
        queue.length = 0;
        if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
        if (logView) logView.innerHTML = '';
      }
    };
    window.__activeLogBuffer = bufObj;

    const flush = () => {
      rafId = 0;
      if (!logView || !queue.length) return;
      const frag = document.createDocumentFragment();
      while (queue.length) {
        const { text, cls } = queue.shift();
        const line = document.createElement('div');
        line.className = 'log-line' + (cls ? ` ${cls}` : '');
        line.textContent = text;
        frag.appendChild(line);
      }
      logView.appendChild(frag);
      while (logView.childElementCount > maxLines && logView.firstElementChild) {
        logView.firstElementChild.remove();
      }
      logView.scrollTop = logView.scrollHeight;
    };

    const pushLine = (text, cls) => {
      if (!text) return;
      queue.push({ text, cls: cls || '' });
      if (queue.length > maxLines) queue.splice(0, queue.length - maxLines);
      if (!rafId) rafId = requestAnimationFrame(flush);
    };

    pushLine.pushPayload = (payload, classify) => {
      if (!payload) return;
      const arr = Array.isArray(payload.lines) ? payload.lines : (payload.line ? [payload.line] : []);
      for (const l of arr) {
        const cls = classify ? classify(l) : '';
        pushLine(l, cls);
      }
    };
    return pushLine;
  }

  // 轻量虚拟列表渲染器（overscan = 8，DOM 常驻 <= 40 行）
  function createVirtualList({ container, rowHeight = 46, overscan = 8, renderRow }) {
    let items = [];
    const onScroll = () => render();
    container.addEventListener('scroll', onScroll, { passive: true });
    const render = () => {
      const total = items.length;
      const viewH = container.clientHeight || 600;
      const scrollTop = container.scrollTop || 0;
      const start = Math.max(0, Math.floor(scrollTop / rowHeight) - overscan);
      const visibleCount = Math.min(40, Math.ceil(viewH / rowHeight) + overscan * 2);
      const end = Math.min(total, start + visibleCount);
      const topPad = start * rowHeight;
      const botPad = Math.max(0, (total - end) * rowHeight);
      let html = `<div style="height:${topPad}px"></div>`;
      for (let i = start; i < end; i++) html += renderRow(items[i], i);
      html += `<div style="height:${botPad}px"></div>`;
      container.innerHTML = html;
    };
    return {
      setItems(next) { items = next || []; render(); },
      destroy() { container.removeEventListener('scroll', onScroll); items = []; container.innerHTML = ''; }
    };
  }

  function sortList(list, sortState, getters) {
    const { key, dir } = sortState;
    const getter = getters[key];
    if (!getter) return list;
    return [...list].sort((a, b) => {
      const va = getter(a);
      const vb = getter(b);
      let cmp = 0;
      if (typeof va === 'string' || typeof vb === 'string') {
        cmp = String(va || '').localeCompare(String(vb || ''));
      } else {
        cmp = (va ?? -1) - (vb ?? -1);
      }
      return dir === 'asc' ? cmp : -cmp;
    });
  }

  function bindTableSort(headSelector, getSort, setSort, onChange) {
    const head = $(headSelector);
    if (!head) return;
    head.addEventListener('click', (e) => {
      const cell = e.target.closest('.sortable');
      if (!cell) return;
      const key = cell.dataset.sort;
      const cur = getSort();
      const next = cur.key === key
        ? { key, dir: cur.dir === 'asc' ? 'desc' : 'asc' }
        : { key, dir: key === 'name' ? 'asc' : 'desc' };
      setSort(next);
      head.querySelectorAll('.sortable').forEach((el) => el.classList.remove('sorted-asc', 'sorted-desc'));
      cell.classList.add(`sorted-${next.dir}`);
      onChange();
    });
  }

  let activeRefreshCount = 0;

  function setListLoading(container, active, text) {
    if (!container) return;
    const refreshBtn = $('#btn-refresh');

    if (active) {
      if (!container.dataset.loadingActive) {
        container.dataset.loadingActive = '1';
        activeRefreshCount += 1;
        if (refreshBtn) refreshBtn.classList.add('spinning');
      }
      const hasRows = !!container.querySelector('[data-row-key], .pip-env-item');
      if (!hasRows) {
        let initEl = container.querySelector('.list-init-loader');
        if (!initEl) {
          container.innerHTML = `<div class="pip-loading list-init-loader"><div><div class="spinner"></div><div class="list-init-text" style="margin-top:8px">${esc(text || '正在加载…')}</div></div></div>`;
        } else {
          const t = initEl.querySelector('.list-init-text');
          if (t && text) t.textContent = text;
        }
      } else {
        container.classList.add('is-refreshing');
        let bar = container.querySelector(':scope > .list-loading-bar');
        if (!bar) {
          bar = document.createElement('div');
          bar.className = 'list-loading-bar';
          bar.innerHTML = '<div class="list-loading-pill"><span class="mini-spinner"></span><span class="list-loading-label"></span></div>';
          container.prepend(bar);
        }
        bar.classList.remove('fading');
        const lbl = bar.querySelector('.list-loading-label');
        if (lbl) lbl.textContent = text || '正在刷新列表…';
      }
    } else {
      if (container.dataset.loadingActive) {
        delete container.dataset.loadingActive;
        activeRefreshCount = Math.max(0, activeRefreshCount - 1);
        if (refreshBtn && activeRefreshCount === 0) refreshBtn.classList.remove('spinning');
      }
      container.classList.remove('is-refreshing');
      const initEl = container.querySelector('.list-init-loader');
      if (initEl) initEl.remove();
      const bar = container.querySelector(':scope > .list-loading-bar');
      if (bar) {
        bar.classList.add('fading');
        setTimeout(() => {
          if (bar.classList.contains('fading')) bar.remove();
        }, 160);
      }
    }
  }

  function patchKeyedRows(container, items, { getKey, getSig, buildRowHtml, emptyHtml, animateRemove = false }) {
    if (!container) return;
    const initEl = container.querySelector('.list-init-loader');
    if (initEl) initEl.remove();
    const bootEl = container.querySelector('.loading-block');
    if (bootEl) bootEl.remove();

    if (!items || !items.length) {
      Array.from(container.querySelectorAll(':scope > [data-row-key]')).forEach((el) => el.remove());
      const prevEmpty = container.querySelector(':scope > .list-empty-state');
      if (emptyHtml) {
        if (prevEmpty) prevEmpty.innerHTML = emptyHtml;
        else {
          const emptyEl = document.createElement('div');
          emptyEl.className = 'pip-loading list-empty-state';
          emptyEl.innerHTML = emptyHtml;
          container.appendChild(emptyEl);
        }
      } else if (prevEmpty) {
        prevEmpty.remove();
      }
      return;
    }

    const prevEmpty = container.querySelector(':scope > .list-empty-state');
    if (prevEmpty) prevEmpty.remove();

    const prevScroll = container.scrollTop;
    const existingMap = new Map();
    for (const child of Array.from(container.children)) {
      if (child.dataset && child.dataset.rowKey && !child.classList.contains('row-leaving')) {
        existingMap.set(child.dataset.rowKey, child);
      }
    }

    let cursor = container.firstElementChild;
    while (cursor && (cursor.classList.contains('list-loading-bar') || cursor.classList.contains('row-leaving'))) {
      cursor = cursor.nextElementSibling;
    }

    for (const item of items) {
      const key = String(getKey(item));
      const sig = String(getSig(item));
      let el = existingMap.get(key);

      if (el) {
        existingMap.delete(key);
        if (el.dataset.sig !== sig) {
          const oldImg = el.querySelector('img.apps-icon');
          const tpl = document.createElement('template');
          tpl.innerHTML = buildRowHtml(item).trim();
          const nextEl = tpl.content.firstElementChild;
          if (oldImg && nextEl) {
            const newImg = nextEl.querySelector('img.apps-icon');
            if (newImg && oldImg.getAttribute('src') === newImg.getAttribute('src')) {
              newImg.replaceWith(oldImg);
            }
          }
          if (nextEl) {
            el.className = nextEl.className;
            for (const attr of Array.from(nextEl.attributes)) {
              if (attr.name !== 'class' && attr.name !== 'data-row-key' && attr.name !== 'data-sig') {
                el.setAttribute(attr.name, attr.value);
              }
            }
            el.replaceChildren(...nextEl.childNodes);
          }
          el.dataset.sig = sig;
        }
      } else {
        const tpl = document.createElement('template');
        tpl.innerHTML = buildRowHtml(item).trim();
        el = tpl.content.firstElementChild;
        el.dataset.rowKey = key;
        el.dataset.sig = sig;
      }

      while (cursor && cursor.classList.contains('row-leaving')) {
        cursor = cursor.nextElementSibling;
      }
      if (cursor === el) {
        cursor = cursor.nextElementSibling;
      } else {
        container.insertBefore(el, cursor);
      }
    }

    const canAnimate = animateRemove && existingMap.size > 0 && existingMap.size <= 5;
    for (const stale of existingMap.values()) {
      if (canAnimate) {
        stale.classList.add('row-leaving');
        setTimeout(() => stale.remove(), 190);
      } else {
        stale.remove();
      }
    }

    if (prevScroll > 0 && Math.abs(container.scrollTop - prevScroll) > 1) {
      container.scrollTop = prevScroll;
    }
  }

  /* ---------------- 数据 ---------------- */

  async function scan(opts = {}) {
    const { force = false, animateRemove = false } = opts;
    const targetList = state.view === 'cluster' ? $('#cluster-grid') : $('#table-body');
    const isInitial = !state.packages.length;
    await runProgressiveStream({
      action: 'scan',
      args: { force },
      body: targetList,
      isScanning: () => false,
      setScanning: () => {},
      showLoading: true,
      loadingText: isInitial ? '正在读取 Homebrew 数据…' : '正在刷新软件列表…',
      busyStatus: isInitial ? '正在读取 Homebrew 数据…' : '正在同步软件列表…',
      failLabel: '读取 Homebrew 失败',
      onEvent: (ev) => {
        if (ev && ev.phase === 'skeleton' && Array.isArray(ev.packages)) {
          state.packages = ev.packages;
          state.clusters = ev.clusters || [];
          setListLoading(targetList, false);
          renderAll({ animateRemove });
          setStatus(`已加载本地骨架（${state.packages.length} 个），正在同步 Homebrew 元数据…`, 'busy');
        }
      },
      onComplete: async (data) => {
        state.packages = data.packages || [];
        state.clusters = data.clusters || [];
        state.overview = data.overview || {};
        state.selected.clear();
        renderAll({ animateRemove });

        const needsSize = force || state.packages.some((p) => p.size == null || p.size < 0);
        if (needsSize) {
          await computeSizes({ force });
        } else {
          setStatus(`已就绪 · ${state.packages.length} 个软件包 · ${state.overview.brewVersion || 'Homebrew'}`, 'ok');
        }
      }
    });
  }

  async function computeSizes(opts = {}) {
    const { force = false } = opts;
    $('#size-progress').hidden = false;
    $('#size-progress-fill').style.width = '0%';
    $('#size-progress-text').textContent = '统计占用…';
    try {
      await runProgressiveStream({
        action: 'computeSizes',
        args: { force },
        body: $('#table-body'),
        isScanning: () => Boolean(state.sizing),
        setScanning: (v) => { state.sizing = v; },
        cancelAction: 'cancelBrewSizes',
        showLoading: false,
        busyStatus: '扫描完成，正在统计磁盘占用…',
        failLabel: '统计占用失败',
        onEvent: (payload) => {
          if (payload.partialSizes) {
            for (const pkg of state.packages) {
              if (payload.partialSizes[pkg.name] != null) pkg.size = payload.partialSizes[pkg.name];
              if (payload.partialMethods && payload.partialMethods[pkg.name] != null) {
                pkg.sizeMethod = payload.partialMethods[pkg.name];
              }
            }
          }
          if (Array.isArray(payload.clusters)) {
            state.clusters = payload.clusters;
          }
          if (payload.done) {
            const pct = Math.round((payload.done / payload.total) * 100);
            $('#size-progress-fill').style.width = `${pct}%`;
            $('#size-progress-text').textContent = `${payload.done}/${payload.total}`;
            renderAll();
          }
        },
        onComplete: (data) => {
          if (data.sizes) {
            for (const pkg of state.packages) {
              if (data.sizes[pkg.name] != null) pkg.size = data.sizes[pkg.name];
              if (data.methods && data.methods[pkg.name] != null) pkg.sizeMethod = data.methods[pkg.name];
            }
          }
          state.clusters = data.clusters || state.clusters;
          state.overview = data.overview || state.overview;
          renderAll();
          setStatus(`已就绪 · ${state.packages.length} 个软件包 · ${state.overview.brewVersion || 'Homebrew'}`, 'ok');
        }
      });
    } finally {
      setTimeout(() => { $('#size-progress').hidden = true; }, 600);
    }
  }

  /* ---------------- 渲染 ---------------- */

  function renderAll(opts = {}) {
    renderOverview();
    renderSidebar();
    renderTable(opts);
    renderClusters(opts);
    if (state.current) {
      const fresh = state.packages.find((p) => p.id === state.current.id);
      if (fresh) openDetail(fresh, true);
      else closeDrawer();
    }
  }

  function renderOverview() {
    const o = state.overview || {};
    const brewCount = (o.formulaCount || 0) + (o.caskCount || 0);
    const brewSize = o.totalSize || 0;
    const brewCache = o.cacheSize || 0;

    // 1. 左侧「全局纵览」（桌面应用 + Homebrew + 各模块空间汇总）
    const appsList = state.apps.list || [];
    const appsCount = appsList.length;
    const appsKnown = state.apps.loaded || appsCount > 0;
    const appsMeasuredBytes = appsList.reduce((sum, a) => sum + (a.size && a.size > 0 ? a.size : 0), 0);
    const totalAppsCount = appsCount + brewCount;

    const dockerObj = state.docker.overview;
    const dockerBytes = dockerObj && dockerObj.running
      ? ((dockerObj.imagesSize || 0) + (dockerObj.containersSize || 0) + (dockerObj.buildCacheSize || 0))
      : 0;
    const npmBytes = state.npm.overview ? ((state.npm.overview.npxTotal || 0) + (state.npm.overview.cacacheSize || 0)) : 0;
    const globalBytes = brewSize + appsMeasuredBytes + dockerBytes + npmBytes;

    $('#stat-global-apps').textContent = (appsKnown || state.packages.length) ? `${totalAppsCount}` : '—';
    $('#stat-global-apps-foot').textContent = appsKnown
      ? `桌面 ${appsCount} · Brew ${brewCount} (${o.formulaCount || 0}F/${o.caskCount || 0}C)`
      : `Brew ${brewCount} (桌面应用扫描中…)`;

    $('#stat-global-size').textContent = fmtBytes(globalBytes);
    const sizeParts = [`Brew ${fmtBytes(brewSize)}`];
    if (appsMeasuredBytes > 0) sizeParts.push(`桌面 ${fmtBytes(appsMeasuredBytes)}`);
    if (dockerBytes > 0) sizeParts.push(`Docker ${fmtBytes(dockerBytes)}`);
    if (npmBytes > 0) sizeParts.push(`npm ${fmtBytes(npmBytes)}`);
    $('#stat-global-size-foot').textContent = sizeParts.join(' · ');

    $('#stat-outdated').textContent = `${o.outdatedCount || 0}`;
    $('#stat-outdated-foot').textContent = (o.outdatedCount || 0) > 0
      ? 'Homebrew 软件包有新版本'
      : '当前版本均已最新';

    const cleanSafeBytes = state.clean.loaded
      ? (state.clean.items || []).filter((it) => it.tier === 0).reduce((s, it) => s + Math.max(0, it.size || 0), 0)
      : 0;
    const cleanableTotal = state.clean.loaded ? (cleanSafeBytes + brewCache) : brewCache;
    $('#stat-cleanable').textContent = fmtBytes(cleanableTotal);
    $('#stat-cleanable-foot').textContent = state.clean.loaded
      ? `安全可清 ${fmtBytes(cleanSafeBytes)} · Brew 缓存 ${fmtBytes(brewCache)}`
      : `Brew 下载缓存 ${fmtBytes(brewCache)}（点开垃圾清理看全量）`;

    // 2. 「按包」菜单专属 Homebrew 概览条
    const brewTotalEl = $('#brew-stat-total');
    if (brewTotalEl) {
      brewTotalEl.textContent = fmtBytes(brewSize);
      $('#brew-stat-total-foot').textContent = `Cellar ${fmtBytes(o.cellarSize || 0)} · Caskroom ${fmtBytes(o.caskroomSize || 0)}`;
      $('#brew-stat-count').textContent = `${brewCount}`;
      $('#brew-stat-count-foot').textContent = `${o.formulaCount || 0} formula · ${o.caskCount || 0} cask`;
      $('#brew-stat-outdated').textContent = `${o.outdatedCount || 0}`;
      $('#brew-stat-cache').textContent = fmtBytes(brewCache);
    }

    // 3. 「桌面应用」菜单专属概览条
    const appsCountEl = $('#apps-stat-count');
    if (appsCountEl) {
      if (!appsKnown) {
        appsCountEl.textContent = '—';
        $('#apps-stat-direct').textContent = '—';
        $('#apps-stat-store').textContent = '—';
        $('#apps-stat-size').textContent = '—';
      } else {
        const directCnt = appsList.filter((a) => a.source !== 'appstore' && a.source !== 'sparkle').length;
        const storeCnt = appsList.filter((a) => a.source === 'appstore').length;
        const sparkleCnt = appsList.filter((a) => a.source === 'sparkle').length;
        appsCountEl.textContent = `${appsCount}`;
        $('#apps-stat-count-foot').textContent = `共识别 ${appsCount} 个非 Brew 桌面应用`;
        $('#apps-stat-direct').textContent = `${directCnt}`;
        $('#apps-stat-store').textContent = `${storeCnt + sparkleCnt}`;
        $('#apps-stat-store-foot').textContent = `App Store ${storeCnt} · Sparkle ${sparkleCnt}`;
        $('#apps-stat-size').textContent = appsMeasuredBytes > 0 ? fmtBytes(appsMeasuredBytes) : '点开计量';
        $('#apps-stat-size-foot').textContent = appsMeasuredBytes > 0 ? '已统计应用包本体占用' : '切换到桌面应用自动统计体积';
      }
    }
  }

  function renderSidebar() {
    const list = state.packages;
    $('#count-all').textContent = list.length;
    $('#count-requested').textContent = list.filter((p) => p.requested).length;
    $('#count-dependency').textContent = list.filter((p) => !p.requested).length;
    $('#count-outdated').textContent = list.filter((p) => p.outdated).length;
    $('#count-removable').textContent = list.filter((p) => p.uninstallable).length;
  }

  function filteredPackages() {
    let list = state.packages;

    switch (state.filter) {
      case 'requested': list = list.filter((p) => p.requested); break;
      case 'dependency': list = list.filter((p) => !p.requested); break;
      case 'outdated': list = list.filter((p) => p.outdated); break;
      case 'removable': list = list.filter((p) => p.uninstallable); break;
      case 'largest': list = [...list].sort((a, b) => (b.size || 0) - (a.size || 0)); break;
      default: break;
    }

    const q = state.query.trim().toLowerCase();
    if (q) {
      list = list.filter((p) =>
        p.name.toLowerCase().includes(q)
        || (p.desc || '').toLowerCase().includes(q)
        || (p.path || '').toLowerCase().includes(q)
        || (p.dependencies || []).some((d) => d.toLowerCase().includes(q))
      );
    }

    if (state.filter === 'largest') return list.slice(0, 20);

    const { key, dir } = state.sort;
    list = [...list].sort((a, b) => {
      let cmp = 0;
      if (key === 'name') cmp = a.name.localeCompare(b.name);
      else if (key === 'size') cmp = (a.size || 0) - (b.size || 0);
      else if (key === 'date') cmp = (a.installedAt || 0) - (b.installedAt || 0);
      return dir === 'asc' ? cmp : -cmp;
    });
    return list;
  }

  function renderTable(opts = {}) {
    const list = filteredPackages();
    const tbody = $('#table-body');
    const empty = $('#empty-state');

    if (!list.length) {
      patchKeyedRows(tbody, [], { getKey: () => '', getSig: () => '', buildRowHtml: () => '' });
      empty.hidden = false;
      updateSelectionStatus();
      return;
    }
    empty.hidden = true;

    const maxSize = Math.max(1, ...list.map((p) => Math.max(0, p.size || 0)));

    patchKeyedRows(tbody, list, {
      animateRemove: !!opts.animateRemove,
      getKey: (p) => p.id,
      getSig: (p) => `${p.version}|${p.size}|${p.outdated ? 1 : 0}|${p.uninstallable ? 1 : 0}|${p.requested ? 1 : 0}|${state.selected.has(p.id) ? 1 : 0}|${maxSize}`,
      buildRowHtml: (p) => {
        const size = p.size;
        const known = size != null && size >= 0;
        const ratio = known && maxSize > 0 ? Math.sqrt(size / maxSize) * 100 : 0;
        const checked = state.selected.has(p.id);

        let statusBadge = '<span class="badge gray">依赖</span>';
        if (p.outdated) statusBadge = '<span class="badge orange"><span class="dot"></span>可升级</span>';
        else if (!p.uninstallable) statusBadge = '<span class="badge gray">受保护</span>';
        else if (p.requested) statusBadge = '<span class="badge green"><span class="dot"></span>可卸载</span>';

        const initial = p.kind === 'cask' ? 'A' : '⌘';

        return `
          <div class="pkg-row${checked ? ' checked-row' : ''}" data-id="${esc(p.id)}">
            <div class="col-check">
              <div class="checkbox${checked ? ' checked' : ''}" data-check="${esc(p.id)}"></div>
            </div>
            <div class="col-name">
              <div class="name-cell">
                <div class="pkg-avatar ${p.kind}">${initial}</div>
                <div class="name-text">
                  <div class="name-main">${esc(p.name)}</div>
                  <div class="name-sub">${esc(p.desc || (p.kind === 'cask' ? '图形应用' : '命令行组件'))}</div>
                </div>
              </div>
            </div>
            <div class="col-version" title="${esc(p.version)}">${esc(p.version || '—')}</div>
            <div class="col-size">
              <div class="size-text${known ? '' : ' unknown'}">${known ? fmtBytes(size) : '统计中'}</div>
              <div class="size-bar"><span style="width:${ratio.toFixed(1)}%"></span></div>
            </div>
            <div class="col-date">${fmtDate(p.installedAt)}</div>
            <div class="col-origin">
              ${p.requested
                ? '<span class="badge blue">主动</span>'
                : '<span class="badge gray">依赖</span>'}
            </div>
            <div class="col-status">${statusBadge}</div>
          </div>`;
      },
    });

    updateSelectionStatus();
  }

  function renderClusters(opts = {}) {
    const grid = $('#cluster-grid');
    let clusters = state.clusters || [];
    const q = state.query.trim().toLowerCase();
    if (q) clusters = clusters.filter((c) => c.root.toLowerCase().includes(q));
    const max = Math.max(1, ...clusters.map((c) => Math.max(0, c.size)));

    patchKeyedRows(grid, clusters, {
      animateRemove: !!opts.animateRemove,
      emptyHtml: q ? '没有匹配的依赖簇' : '暂无数据',
      getKey: (c) => c.root,
      getSig: (c) => `${c.size}|${c.exclusiveCount}|${c.sharedCount}|${c.members.length}|${c.uninstallable ? 1 : 0}|${max}`,
      buildRowHtml: (c) => {
        const ratio = max > 0 ? (Math.max(0, c.size) / max) * 100 : 0;
        return `
          <div class="cluster-card" data-root="${esc(c.root)}">
            <div class="cluster-top">
              <div class="cluster-name">${esc(c.root)}</div>
              <div class="cluster-size">${fmtBytes(c.size)}</div>
            </div>
            <div class="cluster-meta">
              ${c.kind === 'cask' ? '图形应用' : `独占依赖 ${c.exclusiveCount} 个 · 共享依赖 ${c.sharedCount} 个`}
              <br>共 ${c.members.length} 个包 · ${c.uninstallable ? '可整体卸载' : '受依赖保护'}
            </div>
            <div class="cluster-bar"><span style="width:${ratio.toFixed(1)}%"></span></div>
          </div>`;
      },
    });
  }

  function updateSelectionStatus() {
    const count = state.selected.size;
    const batchBtn = $('#btn-batch');

    if (count === 0) {
      setStatus(`已就绪 · ${state.packages.length} 个软件包`, 'ok');
      if (batchBtn) batchBtn.hidden = true;
      return;
    }
    let total = 0;
    let removable = 0;
    for (const pkg of state.packages) {
      if (!state.selected.has(pkg.id)) continue;
      total += Math.max(0, pkg.size || 0);
      if (pkg.uninstallable) removable += 1;
    }
    setStatus(`已选择 ${count} 项，合计 ${fmtBytes(total)}${removable < count ? `（其中 ${removable} 项可卸载）` : ''}`, 'ok');
    if (batchBtn) {
      batchBtn.hidden = false;
      batchBtn.disabled = removable === 0;
    }
  }

  /* ---------------- 详情 ---------------- */

  function openDetail(pkg, keepScroll) {
    if (!pkg) return;
    state.current = pkg;

    const drawer = $('#drawer');
    const scrollTop = keepScroll ? $('.drawer-body').scrollTop : 0;

    $('#drawer-name').textContent = pkg.name;
    $('#drawer-version').textContent = [
      pkg.kind === 'cask' ? '图形应用' : '命令行包',
      pkg.version
    ].filter(Boolean).join(' · ');

    const mark = $('#drawer-mark');
    if (pkg.icon) {
      mark.innerHTML = `<img class="drawer-icon" src="${pkg.icon}" alt="${esc(pkg.name)}">`;
    } else {
      mark.innerHTML = `<span class="kind-dot${pkg.kind === 'cask' ? ' cask' : ''}"></span>`;
    }

    const paths = [pkg.path, ...(pkg.extraPaths || [])].filter(Boolean);

    const descText = pkg.desc
      ? esc(pkg.desc)
      : (pkg.kind === 'cask'
        ? 'Homebrew 图形应用，官方未提供描述信息。'
        : 'Homebrew 命令行包，官方未提供描述信息。');

    const body = `
      <div class="detail-section"><div class="detail-label">说明</div><div class="detail-desc">${descText}</div></div>

      <div class="detail-section">
        <div class="detail-label">安装路径</div>
        ${paths.map((p) => `
          <div class="path-box" style="margin-bottom:6px">
            <div class="path-text">${esc(p)}</div>
            <div class="path-actions">
              <button class="mini-btn" data-reveal="${esc(p)}">显示</button>
              <button class="mini-btn" data-copy="${esc(p)}">复制</button>
            </div>
          </div>`).join('')}
      </div>

      <div class="detail-section">
        <div class="detail-label">信息</div>
        <div class="kv-grid">
          <div class="kv-item"><div class="kv-label">占用空间</div><div class="kv-value">${fmtBytes(pkg.size)}</div></div>
          <div class="kv-item"><div class="kv-label">安装时间</div><div class="kv-value">${fmtDate(pkg.installedAt)}</div></div>
          <div class="kv-item"><div class="kv-label">安装来源</div><div class="kv-value">${pkg.requested ? '主动安装' : '作为依赖安装'}</div></div>
          <div class="kv-item"><div class="kv-label">卸载状态</div><div class="kv-value">${pkg.uninstallable ? '允许卸载' : '受保护'}</div></div>
          <div class="kv-item"><div class="kv-label">统计口径</div><div class="kv-value">${sizeMethodLabel(pkg.sizeMethod)}</div></div>
        </div>
      </div>

      ${pkg.homepage ? `<div class="detail-section"><div class="detail-label">项目主页</div><div class="detail-desc" style="word-break:break-all">${esc(pkg.homepage)}</div></div>` : ''}

      <div class="detail-section">
        <div class="detail-label">依赖的其他包（${(pkg.dependencies || []).length}）</div>
        ${(pkg.dependencies || []).length
          ? `<div class="dep-list">${pkg.dependencies.map((d) => `<span class="dep-chip">${esc(d)}</span>`).join('')}</div>`
          : '<div class="dep-empty">无依赖</div>'}
      </div>

      <div class="detail-section">
        <div class="detail-label">被以下包依赖（${(pkg.dependents || []).length}）</div>
        ${(pkg.dependents || []).length
          ? `<div class="dep-list">${pkg.dependents.map((d) => `<span class="dep-chip warn">${esc(d)}</span>`).join('')}</div>`
          : '<div class="dep-empty">没有其他包依赖它</div>'}
      </div>

      ${pkg.caveats ? `<div class="detail-section"><div class="detail-label">注意事项</div><div class="detail-desc" style="white-space:pre-wrap">${esc(pkg.caveats)}</div></div>` : ''}
    `;

    $('.drawer-body').innerHTML = body;
    $('.drawer-body').scrollTop = scrollTop;

    const foot = $('#drawer-foot');
    const canUpgrade = pkg.outdated && pkg.latestVersion && !pkg.pinned;
    const upgradeBtn = canUpgrade
      ? `<button class="btn primary grow" id="btn-upgrade" title="升级到 ${esc(pkg.latestVersion)}">升级到 ${esc(pkg.latestVersion)}</button>`
      : '';

    if (pkg.uninstallable) {
      foot.innerHTML = `${upgradeBtn}<button class="btn ghost grow" id="btn-uninstall">卸载 ${esc(pkg.name)}</button>`;
      const uninstallBtn = $('#btn-uninstall');
      if (uninstallBtn) uninstallBtn.addEventListener('click', () => beginUninstall(pkg));
    } else {
      foot.innerHTML = `${upgradeBtn}<button class="btn ghost grow" disabled>${esc(pkg.protectionReason || '该包受保护')}</button>`;
    }
    const upgradeButton = $('#btn-upgrade');
    if (upgradeButton) upgradeButton.addEventListener('click', () => beginUpgrade(pkg));

    drawer.classList.remove('hidden');
    $$('.pkg-row').forEach((row) => {
      row.classList.toggle('active', row.dataset.id === pkg.id);
    });
  }

  function closeDrawer() {
    $('#drawer').classList.add('hidden');
    state.current = null;
    $$('.pkg-row').forEach((row) => row.classList.remove('active'));
  }

  /* ---------------- 弹层 ---------------- */

  function showModal({ title, sub, body, actions, dismissible = true, wide = false }) {
    const root = $('#modal-root');
    root.innerHTML = `
      <div class="modal-backdrop">
        <div class="modal${wide ? ' wide' : ''}">
          <div class="modal-head">
            <div class="modal-title">${esc(title)}</div>
            ${sub ? `<div class="modal-sub">${esc(sub)}</div>` : ''}
          </div>
          <div class="modal-body">${body}</div>
          <div class="modal-foot">${actions}</div>
        </div>
      </div>`;

    if (dismissible) {
      root.querySelector('.modal-backdrop').addEventListener('click', (e) => {
        if (e.target === e.currentTarget) closeModal();
      });
    }
    return root;
  }

  function closeModal() {
    $('#modal-root').innerHTML = '';
  }

  /* ---------------- 卸载 ---------------- */

  async function beginUninstall(pkg) {
    if (state.busy) return;
    setStatus('正在分析卸载影响…', 'busy');

    let preview;
    try {
      preview = await call('previewUninstall', { name: pkg.name });
    } catch (err) {
      setStatus('分析失败', 'error');
      toast(err.message);
      return;
    }

    if (preview.blocked) {
      setStatus('该包受保护', 'error');
      showModal({
        title: `无法卸载 ${preview.name}`,
        sub: preview.reason,
        body: `
          <div class="notice warn">该软件包被其他已安装的包依赖，直接卸载会破坏它们。请先卸载依赖它的包，或改用其他方式处理。</div>
          <div class="detail-label" style="margin-top:14px">依赖它的包（${preview.dependents.length}）</div>
          <div class="dep-list">${preview.dependents.map((d) => `<span class="dep-chip warn">${esc(d)}</span>`).join('')}</div>`,
        actions: '<button class="btn primary" id="modal-ok">知道了</button>',
      });
      $('#modal-ok').addEventListener('click', closeModal);
      return;
    }

    setStatus('等待确认', 'ok');

    const orphanBlock = preview.orphansAfter.length
      ? `<div class="detail-label" style="margin-top:14px">卸载后可清理的孤立依赖（${preview.orphansAfter.length} 个，需再执行 autoremove）</div>
         <div class="orphan-list">${preview.orphansAfter.slice(0, 24).map((d) => `<span class="dep-chip">${esc(d)}</span>`).join('')}</div>`
      : '';

    showModal({
      title: `卸载 ${preview.name}`,
      sub: preview.kind === 'cask' ? '图形应用' : '命令行包',
      body: `
        <div class="impact-row"><span class="label">软件本体占用</span><span class="value big">${fmtBytes(preview.size)}</span></div>
        <div class="impact-row"><span class="label">连带可清理依赖</span><span class="value">${fmtBytes(preview.orphansSize)}${preview.orphansAfter.length ? ` · ${preview.orphansAfter.length} 个` : ''}</span></div>
        <div class="impact-row"><span class="label">执行命令</span><span class="value mono">${esc(preview.command)}</span></div>
        ${preview.requiresAdmin ? '<div class="notice warn" style="margin-top:12px">该应用包含 pkg 安装器，卸载时需要管理员授权，系统将弹出密码框。</div>' : ''}
        ${orphanBlock}
        ${(preview.skippedOrphans && preview.skippedOrphans.length)
          ? `<div class="notice info" style="margin-top:12px">另有 ${preview.skippedOrphans.length} 个基础组件（${esc(preview.skippedOrphans.slice(0, 6).join('、'))}${preview.skippedOrphans.length > 6 ? ' 等' : ''}）会被保留，自动清理不会删除它们。</div>`
          : ''}
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn danger" id="modal-confirm">确认卸载</button>`,
    });

    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-confirm').addEventListener('click', () => executeUninstall(pkg));
  }

  async function executeUninstall(pkg) {
    state.busy = true;
    closeModal();
    closeDrawer();

    const logId = 'uninstall-log';
    showModal({
      title: `正在卸载 ${pkg.name}`,
      sub: '以下为 brew 原始输出',
      body: `<div class="log-view" id="log-view"><div class="log-line cmd">$ brew uninstall ${pkg.kind === 'cask' ? '--cask ' : ''}${esc(pkg.name)}</div></div>`,
      actions: '<button class="btn ghost" id="modal-close-log" disabled>执行中…</button>',
      dismissible: false,
    });

    const logView = $('#log-view');
    const append = createBoundedLogAppender(logView, 1000);

    setStatus(`正在卸载 ${pkg.name}…`, 'busy');

    try {
      const result = await call('uninstall', { name: pkg.name, kind: pkg.kind }, (payload) => {
        append.pushPayload(payload, (l) => (l.startsWith('$ ') ? 'cmd' : /error|Error|fail|Fail/.test(l) ? 'err' : ''));
      });

      if (result.code === 0) {
        append('✓ 卸载完成', 'ok');
        setStatus(`${pkg.name} 已卸载，正在刷新…`, 'ok');
        $('#modal-close-log').disabled = false;
        $('#modal-close-log').textContent = '完成';
        $('#modal-close-log').addEventListener('click', closeModal);
        setTimeout(async () => {
          closeModal();
          try { await scan({ animateRemove: true }); } catch (e) { toast(e.message); }
        }, 450);
      } else {
        append(`✗ 卸载失败，退出码 ${result.code}`, 'err');
        setStatus(`卸载失败（退出码 ${result.code}）`, 'error');
        $('#modal-close-log').disabled = false;
        $('#modal-close-log').textContent = '关闭';
        $('#modal-close-log').addEventListener('click', closeModal);
      }
    } catch (err) {
      append(`✗ ${err.message}`, 'err');
      setStatus('卸载失败', 'error');
      $('#modal-close-log').disabled = false;
      $('#modal-close-log').textContent = '关闭';
      $('#modal-close-log').addEventListener('click', closeModal);
    } finally {
      state.busy = false;
    }
  }

  /* ---------------- 批量卸载 ---------------- */

  function beginBatchUninstall() {
    if (state.busy) return;
    const targets = state.packages.filter((p) => state.selected.has(p.id) && p.uninstallable);
    if (!targets.length) {
      toast('选中的项目都受依赖保护，无法卸载');
      return;
    }
    const total = targets.reduce((sum, p) => sum + Math.max(0, p.size || 0), 0);
    const protectedCount = state.selected.size - targets.length;

    showModal({
      title: `批量卸载 ${targets.length} 个软件包`,
      sub: '将按顺序逐个执行，任一失败不影响其余',
      body: `
        <div class="impact-row"><span class="label">合计占用</span><span class="value big">${fmtBytes(total)}</span></div>
        ${protectedCount > 0 ? `<div class="notice warn" style="margin-top:10px">另有 ${protectedCount} 个选中项受依赖保护，将被跳过。</div>` : ''}
        <div class="detail-label" style="margin-top:14px">待卸载清单</div>
        <div class="orphan-list">${targets.map((p) => `<span class="dep-chip">${esc(p.name)}</span>`).join('')}</div>
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn danger" id="modal-confirm">确认卸载</button>`,
    });

    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-confirm').addEventListener('click', () => executeBatchUninstall(targets));
  }

  async function executeBatchUninstall(targets) {
    state.busy = true;
    closeModal();
    closeDrawer();

    showModal({
      title: '正在批量卸载',
      sub: `共 ${targets.length} 个软件包`,
      body: '<div class="log-view" id="log-view"></div>',
      actions: '<button class="btn ghost" id="modal-close-log" disabled>执行中…</button>',
      dismissible: false,
    });

    const logView = $('#log-view');
    const append = (text, cls) => {
      const line = document.createElement('div');
      line.className = 'log-line' + (cls ? ` ${cls}` : '');
      line.textContent = text;
      logView.appendChild(line);
      logView.scrollTop = logView.scrollHeight;
    };

    let ok = 0;
    let failed = 0;

    for (let i = 0; i < targets.length; i += 1) {
      const pkg = targets[i];
      setStatus(`正在卸载 ${pkg.name}（${i + 1}/${targets.length}）…`, 'busy');
      append(`>>> [${i + 1}/${targets.length}] ${pkg.name}`, 'cmd');
      try {
        const result = await call('uninstall', { name: pkg.name, kind: pkg.kind }, (payload) => {
          if (payload && payload.line) append(payload.line);
        });
        if (result.code === 0) {
          ok += 1;
          append(`✓ ${pkg.name} 已卸载`, 'ok');
        } else {
          failed += 1;
          append(`✗ ${pkg.name} 失败（退出码 ${result.code}）`, 'err');
        }
      } catch (err) {
        failed += 1;
        append(`✗ ${pkg.name}：${err.message}`, 'err');
      }
    }

    append('');
    append(`完成：成功 ${ok} 个，失败 ${failed} 个`, failed ? 'err' : 'ok');
    setStatus(`批量卸载完成：成功 ${ok}，失败 ${failed}`, failed ? 'error' : 'ok');

    const btn = $('#modal-close-log');
    btn.disabled = false;
    btn.textContent = '完成';
    btn.addEventListener('click', closeModal);

    state.busy = false;
    setTimeout(async () => {
      closeModal();
      try { await scan({ animateRemove: true }); } catch (e) { toast(e.message); }
    }, 500);
  }

  /* ---------------- 升级 ---------------- */

  async function beginUpgrade(pkg) {
    if (state.busy) return;
    setStatus('正在检查升级信息…', 'busy');

    let preview;
    try {
      preview = await call('previewUpgrade', { name: pkg.name });
    } catch (err) {
      setStatus('检查失败', 'error');
      toast(err.message);
      return;
    }

    if (preview.blocked) {
      setStatus(preview.reason, 'error');
      toast(preview.reason);
      return;
    }

    setStatus('等待确认', 'ok');

    showModal({
      title: `升级 ${preview.name}`,
      sub: preview.kind === 'cask' ? '图形应用' : '命令行包',
      body: `
        <div class="impact-row"><span class="label">当前版本</span><span class="value">${esc(preview.currentVersion)}</span></div>
        <div class="impact-row"><span class="label">升级到</span><span class="value big">${esc(preview.targetVersion)}</span></div>
        <div class="impact-row"><span class="label">执行命令</span><span class="value mono">${esc(preview.command)}</span></div>
        ${preview.requiresAdmin
          ? '<div class="notice warn" style="margin-top:12px">该应用通过 pkg 安装，升级需要管理员授权，系统将弹出密码框；取消则不做任何修改。</div>'
          : ''}
        ${(preview.dependents && preview.dependents.length)
          ? `<div class="notice warn" style="margin-top:10px">
               该包被 ${preview.dependents.length} 个包依赖（${esc(preview.dependents.slice(0, 8).join('、'))}${preview.dependents.length > 8 ? ' 等' : ''}），
               Homebrew 升级时会连带处理它们${(preview.outdatedDependents && preview.outdatedDependents.length)
                 ? `，其中 ${preview.outdatedDependents.length} 个也有新版本，将一并升级`
                 : ''}，并可能继续向上递归。实际下载量可能远大于本包，网络较慢时整个过程可能长达数十分钟。
             </div>`
          : ''}
        ${preview.kind === 'cask'
          ? '<div class="notice info" style="margin-top:10px">如应用正在运行，升级过程中 Homebrew 会先尝试退出它。</div>'
          : ''}
        <div class="notice info" style="margin-top:10px">执行期间请勿关闭窗口；强制退出后 brew 会在后台继续执行，可在终端用 pkill brew 停止。</div>
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn primary" id="modal-confirm">确认升级</button>`,
    });

    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-confirm').addEventListener('click', () => executeUpgrade(preview));
  }

  async function executeUpgrade(preview) {
    state.busy = true;
    closeModal();
    closeDrawer();

    showModal({
      title: `正在升级 ${preview.name}`,
      sub: `${preview.currentVersion} → ${preview.targetVersion}`,
      body: '<div class="log-view" id="log-view"></div>',
      actions: `
        <button class="btn primary" id="modal-retry" hidden>重试升级</button>
        <button class="btn danger" id="modal-cancel-action">取消升级</button>
        <button class="btn ghost" id="modal-close-log" disabled>执行中…</button>`,
      dismissible: false,
    });

    const logView = $('#log-view');
    const append = (text, cls) => {
      const line = document.createElement('div');
      line.className = 'log-line' + (cls ? ` ${cls}` : '');
      line.textContent = text;
      logView.appendChild(line);
      logView.scrollTop = logView.scrollHeight;
    };

    setStatus(`正在升级 ${preview.name}…`, 'busy');

    const finishBtn = $('#modal-close-log');
    const finish = (message, cls) => {
      append(message, cls);
      if (cancelBtn) cancelBtn.hidden = true;
      finishBtn.disabled = false;
      finishBtn.textContent = '完成';
      finishBtn.addEventListener('click', closeModal);
    };

    // 失败/取消后的一键重试：重新走一遍完整升级流程
    const retryBtn = $('#modal-retry');
    const offerRetry = () => {
      if (!retryBtn) return;
      retryBtn.hidden = false;
      retryBtn.addEventListener('click', () => executeUpgrade(preview));
    };

    // 取消：双击确认，终止进程；已下载部分保留供 brew 断点续传
    const cancelBtn = $('#modal-cancel-action');
    const ctx = { phase: 0 };
    if (cancelBtn) {
      cancelBtn.addEventListener('click', async () => {
        if (ctx.phase === 0) {
          ctx.phase = 1;
          cancelBtn.textContent = '确认取消';
          append('→ 再点一次确认取消：将终止任务；已下载部分保留，下次升级断点续传。若已进入安装阶段，建议稍后重跑一次升级收尾', 'cmd');
          return;
        }
        if (ctx.phase === 1) {
          ctx.phase = 2;
          cancelBtn.disabled = true;
          append('正在终止进程…', 'cmd');
          try { await call('cancelAction'); } catch (e) { append(`✗ 取消失败：${e.message}`, 'err'); }
        }
      });
    }

    try {
      const result = await call('upgrade', { name: preview.name, kind: preview.kind }, (payload) => {
        if (payload && payload.line) {
          const isCmd = payload.line.startsWith('$ ');
          const isErr = /error|Error|fail|Fail|Warning:.*deprecated/i.test(payload.line);
          append(payload.line, isCmd ? 'cmd' : isErr ? 'err' : '');
        }
      });

      if (ctx.phase === 2) {
        append(`■ 已取消（退出码 ${result.code}）`, 'cmd');
        append('可在上方日志确认中断位置；已下载部分保留断点，重试时从断点继续', 'cmd');
        setStatus(`${preview.name} 升级已取消`, 'ok');
        if (cancelBtn) cancelBtn.hidden = true;
        finishBtn.disabled = false;
        finishBtn.textContent = '关闭';
        finishBtn.addEventListener('click', closeModal);
        offerRetry();
      } else if (result.code === 0) {
        append(`✓ 升级完成，${preview.name} 当前版本 ${preview.targetVersion}`, 'ok');
        setStatus(`${preview.name} 已升级到 ${preview.targetVersion}，正在刷新…`, 'ok');
        finish(`✓ 升级完成`, 'ok');
        setTimeout(async () => {
          closeModal();
          try { await scan(); } catch (e) { toast(e.message); }
        }, 500);
      } else {
        append(`✗ 升级失败，退出码 ${result.code}，请检查上方日志`, 'err');
        setStatus(`升级失败（退出码 ${result.code}）`, 'error');
        finish('✗ 升级失败', 'err');
        finishBtn.textContent = '关闭';
        offerRetry();
      }
    } catch (err) {
      append(`✗ ${err.message}`, 'err');
      setStatus('升级失败', 'error');
      finish('✗ 出现错误', 'err');
      finishBtn.textContent = '关闭';
      offerRetry();
    } finally {
      state.busy = false;
    }
  }

  /* ---------------- Python 包 ---------------- */

  function pipKindLabel(kind) {
    switch (kind) {
      case 'conda-base': return 'conda base';
      case 'conda-env': return 'conda env';
      case 'brew': return 'brew';
      case 'system': return '系统';
      default: return kind;
    }
  }

  function shortEnvPath(path) {
    if (/^\/Users\/[^/]+\//.test(path)) return path.replace(/^\/Users\/[^/]+/, '~');
    return path;
  }

  async function loadPipEnvironments() {
    const box = $('#pip-envs');
    const isInitial = !state.pip.envs.length;
    setListLoading(box, true, isInitial ? '正在扫描 Python 环境…' : '正在刷新环境…');
    try {
      const envs = await call('pipEnvironments');
      state.pip.envs = envs || [];
      state.pip.loaded = true;
      renderPipEnvs();
      if (state.pip.envs.length && !state.pip.current) {
        selectPipEnv(state.pip.envs[0].id);
      }
    } catch (err) {
      if (!state.pip.envs.length) {
        box.innerHTML = `<div class="pip-loading">${esc(err.message)}</div>`;
      } else {
        toast(err.message);
      }
    } finally {
      setListLoading(box, false);
    }
  }

  function renderPipEnvs() {
    const box = $('#pip-envs');
    patchKeyedRows(box, state.pip.envs, {
      getKey: (e) => e.id,
      getSig: (e) => `${e.name}|${e.kind}|${state.pip.current && state.pip.current.id === e.id ? 1 : 0}`,
      buildRowHtml: (e) => `
        <div class="pip-env-item${state.pip.current && state.pip.current.id === e.id ? ' active' : ''}" data-id="${esc(e.id)}">
          <span class="pip-env-kind ${e.kind}">${pipKindLabel(e.kind)}</span>
          <div class="pip-env-name">${esc(e.name)}</div>
          <div class="pip-env-dir mono" title="${esc(e.id)}">${esc(shortEnvPath(e.id))}</div>
        </div>`,
    });
  }

  async function selectPipEnv(envId) {
    const env = state.pip.envs.find((e) => e.id === envId);
    if (!env) return;
    const changed = !state.pip.current || state.pip.current.id !== env.id;
    state.pip.current = env;
    renderPipEnvs();
    $('#pip-env-title').textContent = env.name;
    $('#pip-env-path').textContent = env.id;
    $('#pip-check').disabled = false;
    await loadPipPackages({ switchEnv: changed });
  }

  async function loadPipPackages(opts = {}) {
    const { switchEnv = false, animateRemove = false } = opts;
    const env = state.pip.current;
    if (!env) return;
    const body = $('#pip-table-body');
    if (switchEnv) {
      body.innerHTML = '';
    }
    const prevOutdated = new Map(
      switchEnv ? [] : state.pip.packages.filter((p) => p.outdated).map((p) => [p.name.toLowerCase(), p])
    );
    await runProgressiveStream({
      action: 'pipPackages',
      args: { id: env.id },
      body,
      showLoading: true,
      loadingText: switchEnv || !state.pip.packages.length ? '正在读取 pip 包…' : '正在刷新包列表…',
      busyStatus: '正在读取 Python pip 包…',
      failLabel: '读取 pip 包失败',
      onComplete: (data) => {
        const next = (data && data.packages) || [];
        for (const p of next) {
          const prev = prevOutdated.get(p.name.toLowerCase());
          if (prev && prev.version === p.version) {
            p.outdated = prev.outdated;
            p.latestVersion = prev.latestVersion;
          }
        }
        state.pip.packages = next;
        renderPipTable({ animateRemove });
        setStatus(`pip 已就绪（共 ${next.length} 个包）`, 'ok');
      },
      onErrorFallback: (targetBody, err) => {
        if (!state.pip.packages.length) {
          targetBody.innerHTML = `<div class="pip-loading">${esc(err.message)}</div>`;
        } else {
          toast(err.message);
        }
      }
    });
  }

  function renderPipTable(opts = {}) {
    const list = sortList(state.pip.packages, state.pip.sort, {
      name: (p) => p.name,
      size: (p) => (p.size != null && p.size >= 0 ? p.size : -1),
    });
    const body = $('#pip-table-body');

    const srcLabel = (pkg) => {
      if (pkg.installer === 'pip') return '<span class="badge green">用户安装</span>';
      if (pkg.installer === 'conda' || pkg.installer === 'condapip') return '<span class="badge gray">conda</span>';
      if (pkg.installer === 'brew') return '<span class="badge blue">brew 依赖</span>';
      return '<span class="badge gray">未知</span>';
    };

    patchKeyedRows(body, list, {
      animateRemove: !!opts.animateRemove,
      emptyHtml: '该环境没有 pip 包（或未安装 pip）',
      getKey: (pkg) => pkg.id || pkg.name,
      getSig: (pkg) => `${pkg.version}|${pkg.size}|${pkg.installer}|${pkg.uninstallable ? 1 : 0}|${pkg.outdated ? 1 : 0}|${pkg.latestVersion || ''}`,
      buildRowHtml: (pkg) => {
        const isPip = pkg.installer === 'pip';
        const upgradeBtn = (isPip && pkg.uninstallable && pkg.outdated && pkg.latestVersion)
          ? `<button class="pip-op-btn" data-pip-upgrade="${esc(pkg.name)}" title="升级到 ${esc(pkg.latestVersion)}">升级</button>`
          : '';
        const uninstallBtn = pkg.uninstallable
          ? `<button class="pip-op-btn danger" data-pip-uninstall="${esc(pkg.name)}">卸载</button>`
          : '';
        const status = pkg.uninstallable
          ? (pkg.outdated ? '<span class="badge orange"><span class="dot"></span>可升级</span>' : '<span class="badge green"><span class="dot"></span>可管理</span>')
          : `<span class="badge gray" title="${esc(pkg.protectionReason)}">受保护</span>`;

        return `
          <div class="pip-row" data-id="${esc(pkg.id)}">
            <div class="pip-name" title="${esc(pkg.name)}">${esc(pkg.name)}</div>
            <div class="pip-ver">${esc(pkg.version)}</div>
            <div class="pip-size">${pkg.size > 0 ? fmtBytes(pkg.size) : '—'}</div>
            <div class="pip-src">${srcLabel(pkg)}</div>
            <div class="pip-status">${status}</div>
            <div class="pip-ops">${upgradeBtn}${uninstallBtn}</div>
          </div>`;
      },
    });
  }

  async function checkPipOutdated() {
    const env = state.pip.current;
    if (!env || state.pip.checking) return;
    state.pip.checking = true;
    const btn = $('#pip-check');
    const body = $('#pip-table-body');
    btn.disabled = true;
    btn.textContent = '检查中…（查询 PyPI）';
    setListLoading(body, true, '正在查询 PyPI 检查可更新包…');
    setStatus('正在查询 PyPI 检查可更新包…', 'busy');
    try {
      const outdated = await call('pipCheckOutdated', { id: env.id });
      const map = {};
      for (const item of outdated || []) map[item.name.toLowerCase()] = item;
      for (const pkg of state.pip.packages) {
        const hit = map[pkg.name.toLowerCase()];
        if (hit) {
          pkg.outdated = true;
          pkg.latestVersion = hit.latestVersion;
        }
      }
      renderPipTable();
      const count = outdated ? outdated.length : 0;
      setStatus(count ? `发现 ${count} 个可更新包` : '所有包均为最新', 'ok');
    } catch (err) {
      setStatus('检查更新失败', 'error');
      toast(err.message);
    } finally {
      setListLoading(body, false);
      state.pip.checking = false;
      btn.disabled = false;
      btn.textContent = '检查更新';
    }
  }

  async function beginPipUninstall(name) {
    const env = state.pip.current;
    const pkg = state.pip.packages.find((p) => p.name === name);
    if (!env || !pkg || state.busy) return;

    showModal({
      title: `卸载 ${pkg.name}`,
      sub: `环境：${env.name}`,
      body: `
        <div class="impact-row"><span class="label">当前版本</span><span class="value">${esc(pkg.version)}</span></div>
        <div class="impact-row"><span class="label">占用</span><span class="value">${pkg.size > 0 ? fmtBytes(pkg.size) : '—'}</span></div>
        <div class="impact-row"><span class="label">执行命令</span><span class="value mono">${esc(env.pythonPath)} -m pip uninstall -y ${esc(pkg.name)}</span></div>
        <div class="notice info" style="margin-top:10px">仅卸载该环境的这一个包；依赖它的脚本会失效，请确认没有程序正在使用。</div>
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn danger" id="modal-confirm">确认卸载</button>`,
    });
    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-confirm').addEventListener('click', () => executePipAction('uninstall', pkg));
  }

  async function beginPipUpgrade(name) {
    const env = state.pip.current;
    const pkg = state.pip.packages.find((p) => p.name === name);
    if (!env || !pkg || state.busy) return;

    showModal({
      title: `升级 ${pkg.name}`,
      sub: `环境：${env.name}`,
      body: `
        <div class="impact-row"><span class="label">当前版本</span><span class="value">${esc(pkg.version)}</span></div>
        <div class="impact-row"><span class="label">升级到</span><span class="value big">${esc(pkg.latestVersion)}</span></div>
        <div class="impact-row"><span class="label">执行命令</span><span class="value mono">${esc(env.pythonPath)} -m pip install -U ${esc(pkg.name)}</span></div>
        <div class="notice info" style="margin-top:10px">升级从 PyPI 下载新版本，网络较慢时可能需要几分钟。</div>
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn primary" id="modal-confirm">确认升级</button>`,
    });
    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-confirm').addEventListener('click', () => executePipAction('upgrade', pkg));
  }

  async function executePipAction(action, pkg) {
    state.busy = true;
    closeModal();
    const env = state.pip.current;

    const isUpgrade = action === 'upgrade';
    showModal({
      title: `${isUpgrade ? '正在升级' : '正在卸载'} ${pkg.name}`,
      sub: `环境：${env.name}`,
      body: '<div class="log-view" id="log-view"></div>',
      actions: `
        <button class="btn primary" id="modal-retry" hidden>${isUpgrade ? '重试升级' : '重试卸载'}</button>
        <button class="btn danger" id="modal-cancel-action" hidden>取消升级</button>
        <button class="btn ghost" id="modal-close-log" disabled>执行中…</button>`,
      dismissible: false,
    });

    const logView = $('#log-view');
    const append = (text, cls) => {
      const line = document.createElement('div');
      line.className = 'log-line' + (cls ? ` ${cls}` : '');
      line.textContent = text;
      logView.appendChild(line);
      logView.scrollTop = logView.scrollHeight;
    };

    const finishBtn = $('#modal-close-log');

    // 失败/取消后的一键重试；卸载任务的取消按钮默认隐藏，仅升级执行中显示
    const retryBtn = $('#modal-retry');
    const offerRetry = () => {
      if (!retryBtn) return;
      retryBtn.hidden = false;
      retryBtn.addEventListener('click', () => executePipAction(action, pkg));
    };

    const cancelBtn = $('#modal-cancel-action');
    if (cancelBtn && isUpgrade) cancelBtn.hidden = false;
    const ctx = { phase: 0 };
    if (cancelBtn && isUpgrade) {
      cancelBtn.addEventListener('click', async () => {
        if (ctx.phase === 0) {
          ctx.phase = 1;
          cancelBtn.textContent = '确认取消';
          append('→ 再点一次确认取消：将终止当前 pip 任务', 'cmd');
          return;
        }
        if (ctx.phase === 1) {
          ctx.phase = 2;
          cancelBtn.disabled = true;
          append('正在终止进程…', 'cmd');
          try { await call('cancelAction'); } catch (e) { append(`✗ 取消失败：${e.message}`, 'err'); }
        }
      });
    }

    try {
      const result = await call(isUpgrade ? 'pipUpgrade' : 'pipUninstall', {
        id: env.id,
        name: pkg.name,
      }, (payload) => {
        if (payload && payload.line) {
          append(payload.line, payload.line.startsWith('$ ') ? 'cmd' : '');
        }
      });

      if (ctx.phase === 2) {
        append(`■ 已取消（退出码 ${result.code}）`, 'cmd');
        setStatus(`${pkg.name} 操作已取消`, 'ok');
        if (cancelBtn) cancelBtn.hidden = true;
        finishBtn.disabled = false;
        finishBtn.textContent = '关闭';
        finishBtn.addEventListener('click', closeModal);
        offerRetry();
      } else if (result.code === 0) {
        append(isUpgrade ? '✓ 升级完成' : '✓ 卸载完成', 'ok');
        setStatus(isUpgrade ? `${pkg.name} 已升级` : `${pkg.name} 已卸载`, 'ok');
        if (cancelBtn) cancelBtn.hidden = true;
        finishBtn.disabled = false;
        finishBtn.textContent = '完成';
        finishBtn.addEventListener('click', closeModal);
        setTimeout(async () => {
          closeModal();
          await loadPipPackages({ animateRemove: !isUpgrade });
        }, 420);
      } else {
        append(`✗ 失败，退出码 ${result.code}`, 'err');
        setStatus('操作失败', 'error');
        if (cancelBtn) cancelBtn.hidden = true;
        finishBtn.disabled = false;
        finishBtn.textContent = '关闭';
        finishBtn.addEventListener('click', closeModal);
        offerRetry();
      }
    } catch (err) {
      append(`✗ ${err.message}`, 'err');
      setStatus('操作失败', 'error');
      if (cancelBtn) cancelBtn.hidden = true;
      finishBtn.disabled = false;
      finishBtn.textContent = '关闭';
      finishBtn.addEventListener('click', closeModal);
      offerRetry();
    } finally {
      state.busy = false;
    }
  }

  /* ---------------- 桌面应用 ---------------- */

  function appSourceBadge(source) {
    if (source === 'appstore') return '<span class="badge cask">App Store</span>';
    if (source === 'sparkle') return '<span class="badge leaf">Sparkle</span>';
    return '<span class="badge dep">独立安装</span>';
  }

  async function loadDesktopApps(opts = {}) {
    const { force = false, animateRemove = false, label } = opts;
    const body = $('#apps-table-body');
    const isInitial = !state.apps.loaded;
    setListLoading(body, true, label || (isInitial ? '正在扫描桌面应用…' : '正在刷新应用列表…'));
    try {
      const data = await call('desktopAppsScan', { force });
      state.apps.list = data.apps || [];
      state.apps.hasMas = !!data.hasMas;
      state.apps.loaded = true;
      renderDesktopApps({ animateRemove });
      renderOverview();

      const needSizeCount = state.apps.list.filter((a) => a.size == null || a.size < 0).length;
      if (needSizeCount > 0 || force) {
        await runProgressiveStream({
          action: 'desktopAppsSizes',
          args: { force },
          body,
          isScanning: () => Boolean(state.apps.sizing),
          setScanning: (v) => { state.apps.sizing = v; },
          cancelAction: 'cancelDesktopSizes',
          showLoading: false,
          busyStatus: '正在统计桌面应用占用…',
          progressLabel: '正在统计桌面应用占用',
          failLabel: '桌面应用体积统计失败',
          onEvent: (payload) => {
            if (payload.partialSizes) {
              for (const app of state.apps.list) {
                if (payload.partialSizes[app.id] != null) app.size = payload.partialSizes[app.id];
              }
              renderDesktopApps();
            }
            if (payload.done) {
              setStatus(`正在统计桌面应用占用 ${payload.done}/${payload.total || state.apps.list.length}…`, 'busy');
            }
          },
          onComplete: (sizeRes) => {
            if (sizeRes && sizeRes.sizes) {
              for (const app of state.apps.list) {
                if (sizeRes.sizes[app.id] != null) app.size = sizeRes.sizes[app.id];
              }
            }
            renderDesktopApps();
            renderOverview();
            setStatus(`桌面应用已就绪（共 ${state.apps.list.length} 个）`, 'ok');
          }
        });
      } else {
        setStatus(`桌面应用已就绪（共 ${state.apps.list.length} 个）`, 'ok');
      }
    } catch (err) {
      state.apps.sizing = false;
      if (!state.apps.list.length) {
        body.innerHTML = `<div class="pip-loading">读取失败：${esc(err.message)}</div>`;
      } else {
        toast(`刷新失败：${esc(err.message)}`);
      }
    } finally {
      setListLoading(body, false);
    }
  }

  function renderDesktopApps(opts = {}) {
    const body = $('#apps-table-body');
    const q = (state.query || '').trim().toLowerCase();
    const filtered = state.apps.list.filter((app) => {
      if (!q) return true;
      return app.name.toLowerCase().includes(q)
        || (app.displayName || '').toLowerCase().includes(q)
        || (app.bundleId || '').toLowerCase().includes(q)
        || app.path.toLowerCase().includes(q);
    });
    const list = sortList(filtered, state.apps.sort, {
      name: (a) => a.name,
      size: (a) => (a.size != null && a.size >= 0 ? a.size : -1),
      date: (a) => a.lastUsedAt || a.installedAt || 0,
    });

    const sub = $('#apps-sub');
    if (sub) {
      const outdatedCount = state.apps.list.filter((a) => a.outdated).length;
      sub.textContent = `共 ${state.apps.list.length} 个非 Homebrew 桌面应用`
        + (outdatedCount > 0 ? ` · ${outdatedCount} 个可更新` : '')
        + (state.apps.hasMas ? ' · 已就绪 mas CLI' : '');
    }

    patchKeyedRows(body, list, {
      animateRemove: !!opts.animateRemove,
      emptyHtml: '没有匹配的桌面应用',
      getKey: (app) => app.id,
      getSig: (app) => `${app.version}|${app.buildVersion}|${app.size}|${app.lastUsedAt || 0}|${app.installedAt || 0}|${app.source}|${app.outdated ? 1 : 0}|${app.latestVersion || ''}|${app.isRunning ? 1 : 0}|${app.uninstallable ? 1 : 0}|${app.hasNativeUninstaller ? 1 : 0}|${app.icon ? app.icon.length : 0}`,
      buildRowHtml: (app) => {
        const iconHtml = app.icon
          ? `<img class="apps-icon" src="${app.icon}" alt="">`
          : `<div class="apps-icon-fallback">${esc((app.name || '?').slice(0, 1).toUpperCase())}</div>`;

        const baseSub = (app.displayName && app.displayName !== app.name)
          ? `${app.displayName} · ${app.bundleId || app.path}`
          : (app.bundleId || app.path);
        const subText = app.hasNativeUninstaller ? `${baseSub} · 含官方卸载器` : baseSub;

        const verHtml = app.outdated && app.latestVersion
          ? `${esc(app.version || '—')} <span class="ver-next">→ ${esc(app.latestVersion)}</span>`
          : esc(app.version || '—');

        let statusHtml = '<span class="badge ok">已安装</span>';
        if (!app.uninstallable) {
          statusHtml = `<span class="badge protected" title="${esc(app.protectionReason)}">受保护</span>`;
        } else if (app.outdated) {
          statusHtml = '<span class="badge outdated">可更新</span>';
        } else if (app.isRunning) {
          statusHtml = '<span class="badge leaf">运行中</span>';
        }

        const canUpdate = app.outdated || (app.source === 'appstore' && !!app.appStoreId);
        const updateBtnLabel = app.outdated ? '更新' : (app.source === 'appstore' ? 'App Store' : '更新');
        const dateVal = app.lastUsedAt || app.installedAt;
        const dateTip = [
          app.lastUsedAt ? `最近使用：${fmtDate(app.lastUsedAt)}` : '最近使用：无记录',
          app.installedAt ? `安装时间：${fmtDate(app.installedAt)}` : ''
        ].filter(Boolean).join(' · ');
        const dateTag = app.lastUsedAt ? '' : (app.installedAt ? ' (装)' : '');

        return `
          <div class="apps-row">
            <div class="apps-app-cell">
              ${iconHtml}
              <div class="apps-name-wrap">
                <div class="apps-name" title="${esc(app.path)}">${esc(app.name)}</div>
                <div class="apps-meta" title="${esc(subText)}">${esc(subText)}</div>
              </div>
            </div>
            <div class="apps-ver">${verHtml}</div>
            <div class="apps-size">${app.size >= 0 ? fmtBytes(app.size) : '统计中'}</div>
            <div class="clean-date" title="${esc(dateTip)}">${fmtDate(dateVal)}${dateTag}</div>
            <div>${appSourceBadge(app.source)}</div>
            <div>${statusHtml}</div>
            <div class="apps-ops">
              ${canUpdate ? `<button class="pip-op-btn" data-app-upgrade="${esc(app.id)}">${updateBtnLabel}</button>` : ''}
              <button class="pip-op-btn" data-app-reveal="${esc(app.path)}" title="在访达中显示">定位</button>
              <button class="pip-op-btn danger" data-app-uninstall="${esc(app.id)}" ${app.uninstallable ? '' : 'disabled'}>卸载</button>
            </div>
          </div>
        `;
      },
    });
  }

  async function checkDesktopAppsOutdated() {
    if (!state.apps.loaded || state.apps.checking) return;
    state.apps.checking = true;
    const btn = $('#apps-check');
    const body = $('#apps-table-body');
    btn.disabled = true;
    btn.textContent = '检查中…';
    setListLoading(body, true, '正在检查应用更新…');
    setStatus('正在检查桌面应用更新（App Store / Sparkle）…', 'busy');
    try {
      const data = await call('desktopAppsCheckOutdated');
      const updates = data.updates || [];
      const byId = new Map(updates.map((u) => [u.id, u]));
      let count = 0;
      for (const app of state.apps.list) {
        const u = byId.get(app.id);
        if (u) {
          app.outdated = !!u.outdated;
          app.latestVersion = u.latestVersion || '';
          app.updateDownloadURL = u.updateDownloadURL || '';
          if (app.outdated) count += 1;
        }
      }
      renderDesktopApps();
      toast(count > 0 ? `发现 ${count} 个应用有新版本` : '可检测的应用均已是最新版本');
      setStatus(count > 0 ? `发现 ${count} 个可更新桌面应用` : '桌面应用检查完成', 'ok');
    } catch (err) {
      toast(`检查更新失败：${err.message}`);
      setStatus('检查更新失败', 'error');
    } finally {
      setListLoading(body, false);
      state.apps.checking = false;
      btn.disabled = false;
      btn.textContent = '检查更新';
    }
  }

  function artifactCategoryBadge(cat) {
    if (cat === 'config') return '<span class="apps-cat-pill cfg">配置目录</span>';
    if (cat === 'system') return '<span class="apps-cat-pill sys">系统服务</span>';
    return '<span class="apps-cat-pill cache">本地缓存</span>';
  }

  function permStatusBadge(status) {
    if (status === 'granted') return '<span class="apps-cat-pill granted">已勾选允许</span>';
    if (status === 'denied') return '<span class="apps-cat-pill denied">已设拒绝</span>';
    return '<span class="apps-cat-pill perm">系统权限</span>';
  }

  async function beginDesktopAppUninstall(appId) {
    const app = state.apps.list.find((a) => a.id === appId);
    if (!app || state.busy) return;

    let preview;
    try {
      setStatus(`正在扫描 ${app.name} 关联文件夹与系统权限…`, 'busy');
      preview = await call('desktopAppPreviewUninstall', { id: appId });
      setStatus('就绪', 'ok');
    } catch (err) {
      setStatus('预览失败', 'error');
      toast(err.message);
      return;
    }

    if (preview.blocked) {
      toast(preview.reason || '该应用受保护，无法卸载');
      return;
    }

    const native = preview.nativeUninstaller;
    const net = preview.networkInfo || {};
    const allItems = [
      ...(preview.configItems || []),
      ...(preview.cacheItems || []),
      ...(preview.systemItems || []),
    ];
    const perms = preview.permissions || [];

    let nativeHtml = '';
    if (native && native.kind === 'app') {
      nativeHtml = `
        <div class="notice info" style="margin-top:10px">
          检测到 <b>${esc(native.label)}</b>：<span class="mono">${esc(native.path)}</span><br>
          建议点击下方「启动原厂卸载器」执行官方卸载，或勾选下方目录直接由本工具深度移除。
        </div>`;
    } else if (native && native.kind === 'script') {
      nativeHtml = `
        <label class="apps-check-row">
          <input type="checkbox" id="app-opt-native">
          <span>同时执行 <b>${esc(native.label)}</b>（默认关闭，建议先核对脚本内容再按需勾选）</span>
          <button type="button" class="pip-op-btn apps-mini-reveal" data-modal-reveal="${esc(native.path)}" style="margin-left:auto">查看脚本</button>
        </label>`;
    }

    let netHtml = '';
    if (net.hasSystemExtension) {
      netHtml += `<div class="notice info" style="margin-top:8px">包含 macOS 系统扩展 (SystemExtension)，将通过系统标准回收接口移除以触发扩展自动注销。</div>`;
    }
    if ((net.vpnServices && net.vpnServices.length) || net.localProxyActive) {
      const descParts = [];
      if (net.vpnServices && net.vpnServices.length) descParts.push(`断开并移除 VPN 配置（${net.vpnServices.join('、')}）`);
      if (net.localProxyActive) descParts.push(`关闭指向 ${net.localProxyDetail} 的系统代理开关（防止卸载后断网）`);
      netHtml += `
        <label class="apps-check-row">
          <input type="checkbox" id="app-opt-network" checked>
          <span>${esc(descParts.join('；'))}</span>
        </label>`;
    }

    const foldersSectionHtml = `
      <div class="apps-section">
        <div class="apps-section-head">
          <div class="apps-section-title" id="apps-folder-summary">关联文件夹与配置目录</div>
          ${allItems.length ? `
            <div class="apps-quick-btns">
              <button type="button" class="apps-link-btn" data-folder-sel="all">全选</button>
              <button type="button" class="apps-link-btn" data-folder-sel="cache">仅选缓存(保留配置)</button>
              <button type="button" class="apps-link-btn" data-folder-sel="none">全不选</button>
            </div>` : ''}
        </div>
        ${allItems.length ? `
          <div class="apps-checklist" id="apps-folder-list">
            ${allItems.map((it) => `
              <label class="apps-check-item">
                <input type="checkbox" class="app-folder-check" data-path="${esc(it.path)}" data-cat="${esc(it.category)}" data-size="${it.size || 0}" checked>
                <div class="apps-item-main">
                  <div class="apps-item-top">
                    ${artifactCategoryBadge(it.category)}
                    <span class="apps-item-label">${esc(it.label)}</span>
                    <span class="apps-item-size">${it.size > 0 ? fmtBytes(it.size) : ''}</span>
                  </div>
                  <div class="apps-item-path mono" title="${esc(it.path)}">${esc(it.path)}</div>
                </div>
                ${it.kind !== 'pkg-receipt' ? `<button type="button" class="pip-op-btn apps-mini-reveal" data-modal-reveal="${esc(it.path)}" title="在访达中查看该目录">查看</button>` : ''}
              </label>
            `).join('')}
          </div>
        ` : '<div class="apps-empty-box">该应用尚未在本地（如用户主目录或 ~/Library）生成配置或缓存文件夹。</div>'}
      </div>
    `;

    const permsSectionHtml = `
      <div class="apps-section">
        <div class="apps-section-head">
          <div class="apps-section-title" id="apps-perm-summary">关联系统权限与隐私授权信息</div>
          ${perms.length ? `
            <div class="apps-quick-btns">
              <button type="button" class="apps-link-btn" data-perm-sel="all">全选</button>
              <button type="button" class="apps-link-btn" data-perm-sel="none">全不选</button>
            </div>` : ''}
        </div>
        ${perms.length ? `
          <div class="apps-checklist" id="apps-perm-list">
            ${perms.map((p) => `
              <label class="apps-check-item">
                <input type="checkbox" class="app-perm-check" data-perm-id="${esc(p.id)}" checked>
                <div class="apps-item-main">
                  <div class="apps-item-top">
                    ${permStatusBadge(p.status)}
                    <span class="apps-item-label">${esc(p.label)}</span>
                    <span class="apps-item-svc mono">${esc(p.service)}</span>
                  </div>
                  <div class="apps-item-path" title="${esc(p.detail)}">${esc(p.detail)}</div>
                </div>
              </label>
            `).join('')}
          </div>
        ` : '<div class="apps-empty-box">未检测到注册的系统权限记录。</div>'}
      </div>
    `;

    showModal({
      title: `卸载 ${app.name}`,
      sub: `${app.path}${app.bundleId ? ` · ${app.bundleId}` : ''}`,
      wide: true,
      body: `
        <div class="impact-row"><span class="label">版本</span><span class="value">${esc(app.version || '—')}</span></div>
        <div class="impact-row"><span class="label">应用本体占用</span><span class="value">${app.size >= 0 ? fmtBytes(app.size) : '—'}</span></div>
        <div class="impact-row apps-mode-row">
          <span class="label">删除方式</span>
          <div class="apps-mode-switch" id="apps-delete-mode">
            <label class="apps-mode-opt active">
              <input type="radio" name="app-delete-mode" value="quarantine" checked>
              <span>安全隔离区（推荐 · 一键还原）</span>
            </label>
            <label class="apps-mode-opt">
              <input type="radio" name="app-delete-mode" value="trash">
              <span>移至废纸篓</span>
            </label>
            <label class="apps-mode-opt">
              <input type="radio" name="app-delete-mode" value="permanent">
              <span>永久删除</span>
            </label>
          </div>
        </div>
        <div class="notice warn" id="apps-permanent-warn" style="margin-top:8px" hidden>永久删除将直接从磁盘抹除应用本体及所勾选的文件夹，不经过隔离区或废纸篓且无法恢复。</div>
        ${preview.isRunning ? '<div class="notice warn" style="margin-top:8px">该应用（或附属插件进程）正在运行，卸载前将先自动退出。</div>' : ''}
        ${preview.requiresAdmin ? '<div class="notice info" style="margin-top:8px">涉及管理员权限项，所有提权步骤已合并，仅需一次系统密码或触控 ID 授权。</div>' : ''}
        ${nativeHtml}
        ${netHtml}
        ${foldersSectionHtml}
        ${permsSectionHtml}
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        ${native && native.kind === 'app' ? '<button class="btn ghost" id="modal-open-native">启动原厂卸载器</button>' : ''}
        <button class="btn danger" id="modal-confirm">移入隔离区并卸载</button>`,
    });

    const syncDeleteModeUI = () => {
      const mode = document.querySelector('input[name="app-delete-mode"]:checked')?.value || 'quarantine';
      $$('#apps-delete-mode .apps-mode-opt').forEach((lbl) => {
        const input = lbl.querySelector('input');
        lbl.classList.toggle('active', !!(input && input.checked));
      });
      const warnEl = $('#apps-permanent-warn');
      if (warnEl) warnEl.hidden = (mode !== 'permanent');
      const confirmBtn = $('#modal-confirm');
      if (confirmBtn) {
        confirmBtn.textContent = mode === 'permanent'
          ? '永久删除并清理勾选'
          : (mode === 'trash' ? '移至废纸篓并卸载' : '移入隔离区并卸载');
      }
    };

    const updateSummaries = () => {
      const folderChecks = $$('.app-folder-check');
      if (folderChecks.length) {
        const picked = folderChecks.filter((c) => c.checked);
        const bytes = picked.reduce((acc, c) => acc + Number(c.dataset.size || 0), 0);
        $('#apps-folder-summary').textContent = `关联文件夹与配置目录（已勾选 ${picked.length} / ${folderChecks.length} 项${bytes > 0 ? `，共 ${fmtBytes(bytes)}` : ''}）`;
      }
      const permChecks = $$('.app-perm-check');
      if (permChecks.length) {
        const picked = permChecks.filter((c) => c.checked);
        $('#apps-perm-summary').textContent = `关联系统权限与隐私授权信息（已勾选清除 ${picked.length} / ${permChecks.length} 项）`;
      }
    };
    updateSummaries();

    $('#modal-root').addEventListener('change', (e) => {
      if (e.target.matches('.app-folder-check, .app-perm-check')) {
        updateSummaries();
      } else if (e.target.name === 'app-delete-mode') {
        syncDeleteModeUI();
      }
    });

    $$('[data-folder-sel]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const mode = btn.dataset.folderSel;
        $$('.app-folder-check').forEach((c) => {
          if (mode === 'all') c.checked = true;
          else if (mode === 'none') c.checked = false;
          else if (mode === 'cache') c.checked = (c.dataset.cat === 'cache');
        });
        updateSummaries();
      });
    });

    $$('[data-perm-sel]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const check = btn.dataset.permSel === 'all';
        $$('.app-perm-check').forEach((c) => { c.checked = check; });
        updateSummaries();
      });
    });

    $$('[data-modal-reveal]').forEach((btn) => {
      btn.addEventListener('click', (e) => {
        e.preventDefault();
        e.stopPropagation();
        call('reveal', { path: btn.dataset.modalReveal });
      });
    });

    $('#modal-cancel').addEventListener('click', closeModal);
    const openNativeBtn = $('#modal-open-native');
    if (openNativeBtn) {
      openNativeBtn.addEventListener('click', async () => {
        try {
          await call('desktopAppOpenUninstaller', { id: app.id });
          closeModal();
          toast('已启动官方卸载程序，完成后可点击右上角刷新列表');
        } catch (e) {
          toast(e.message);
        }
      });
    }
    $('#modal-confirm').addEventListener('click', () => {
      const deleteMode = document.querySelector('input[name="app-delete-mode"]:checked')?.value || 'trash';
      const selectedPaths = $$('.app-folder-check').filter((c) => c.checked).map((c) => c.dataset.path);
      const selectedPermissions = $$('.app-perm-check').filter((c) => c.checked).map((c) => c.dataset.permId);
      executeDesktopAppAction('uninstall', app, {
        deleteMode,
        runNativeScript: $('#app-opt-native') ? !!$('#app-opt-native').checked : false,
        resetNetwork: $('#app-opt-network') ? !!$('#app-opt-network').checked : false,
        selectedPaths,
        selectedPermissions,
      });
    });
  }

  async function beginDesktopAppUpgrade(appId) {
    const app = state.apps.list.find((a) => a.id === appId);
    if (!app || state.busy) return;

    const isAppStore = app.source === 'appstore';
    const methodText = isAppStore
      ? (state.apps.hasMas ? `通过 mas CLI 更新（id: ${app.appStoreId}）` : '打开 App Store 应用页面进行更新')
      : `从 Sparkle 更新源下载并替换安装`;

    showModal({
      title: `更新 ${app.name}`,
      sub: app.path,
      body: `
        <div class="impact-row"><span class="label">当前版本</span><span class="value">${esc(app.version || '—')}</span></div>
        ${app.latestVersion ? `<div class="impact-row"><span class="label">最新版本</span><span class="value big">${esc(app.latestVersion)}</span></div>` : ''}
        <div class="impact-row"><span class="label">更新方式</span><span class="value">${esc(methodText)}</span></div>
        ${app.requiresAdmin && !isAppStore ? '<div class="notice info" style="margin-top:10px">替换应用需要管理员权限，稍后将弹出系统授权框。</div>' : ''}
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn primary" id="modal-confirm">确认更新</button>`,
    });
    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-confirm').addEventListener('click', () => executeDesktopAppAction('upgrade', app, {}));
  }

  async function executeDesktopAppAction(action, app, extra) {
    state.busy = true;
    closeModal();
    const isUpgrade = action === 'upgrade';

    showModal({
      title: `${isUpgrade ? '正在更新' : '正在卸载'} ${app.name}`,
      sub: app.path,
      body: '<div class="log-view" id="log-view"></div>',
      actions: '<button class="btn ghost" id="modal-close-log" disabled>执行中…</button>',
      dismissible: false,
    });

    const logView = $('#log-view');
    const append = (text, cls) => {
      const line = document.createElement('div');
      line.className = 'log-line' + (cls ? ` ${cls}` : '');
      line.textContent = text;
      logView.appendChild(line);
      logView.scrollTop = logView.scrollHeight;
    };
    const finishBtn = $('#modal-close-log');

    try {
      const result = await call(
        isUpgrade ? 'desktopAppUpgrade' : 'desktopAppUninstall',
        isUpgrade ? { id: app.id } : {
          id: app.id,
          deleteMode: extra.deleteMode || 'trash',
          runNativeScript: !!extra.runNativeScript,
          resetNetwork: !!extra.resetNetwork,
          selectedPaths: extra.selectedPaths || [],
          selectedPermissions: extra.selectedPermissions || [],
        },
        (payload) => {
          if (payload && payload.line) {
            append(payload.line, payload.line.startsWith('$ ') ? 'cmd' : '');
          }
        }
      );

      if (result.code === 0) {
        append(isUpgrade ? '✓ 更新操作完成' : '✓ 卸载完成', 'ok');
        setStatus(isUpgrade ? `${app.name} 更新操作完成` : `${app.name} 已卸载`, 'ok');
        finishBtn.disabled = false;
        finishBtn.textContent = '完成';
        finishBtn.addEventListener('click', closeModal);
        setTimeout(async () => {
          closeModal();
          await loadDesktopApps({ animateRemove: !isUpgrade, label: '正在同步应用列表…' });
        }, 380);
      } else {
        append(`✗ 操作失败，退出码 ${result.code}`, 'err');
        setStatus('操作失败', 'error');
        finishBtn.disabled = false;
        finishBtn.textContent = '关闭';
        finishBtn.addEventListener('click', closeModal);
      }
    } catch (err) {
      append(`✗ ${err.message}`, 'err');
      setStatus('操作失败', 'error');
      finishBtn.disabled = false;
      finishBtn.textContent = '关闭';
      finishBtn.addEventListener('click', closeModal);
    } finally {
      state.busy = false;
    }
  }

  /* ---------------- Docker 管理 ---------------- */

  async function loadDockerOverview(opts = {}) {
    const { animateRemove = false } = opts;
    const activeBody = state.docker.tab === 'containers'
      ? $('#docker-containers-body')
      : (state.docker.tab === 'volumes' ? $('#docker-volumes-body') : $('#docker-images-body'));
    const isInitial = !state.docker.loaded;
    await runProgressiveStream({
      action: 'dockerOverview',
      args: {},
      body: activeBody,
      showLoading: true,
      loadingText: isInitial ? '正在读取 Docker 状态与空间占用…' : '正在刷新 Docker 列表…',
      busyStatus: '正在扫描 Docker 镜像、容器与构建缓存…',
      failLabel: '读取 Docker 失败',
      onComplete: (data) => {
        state.docker.overview = data;
        state.docker.loaded = true;
        renderDockerView({ animateRemove });
        renderOverview();
        if (data.running) {
          setStatus(`Docker v${data.serverVersion} · ${data.imagesCount} 个镜像 · ${data.containersCount} 个容器`, 'ok');
        } else {
          setStatus(data.installed ? 'Docker 服务未运行' : '未安装 Docker', 'ok');
        }
      }
    });
  }

  function renderDockerView(opts = {}) {
    const o = state.docker.overview;
    if (!o) return;

    $('#docker-images-size').textContent = o.running ? fmtBytes(o.imagesSize || 0) : '—';
    $('#docker-images-foot').textContent = o.running ? `${o.imagesCount} 个 · 可回收 ${fmtBytes(o.imagesReclaimable || 0)}` : '需要启动 Docker';
    $('#docker-containers-size').textContent = o.running ? fmtBytes(o.containersSize || 0) : '—';
    $('#docker-containers-foot').textContent = o.running ? `${o.containersCount} 个 · 可回收 ${fmtBytes(o.containersReclaimable || 0)}` : '—';
    $('#docker-build-size').textContent = o.running ? fmtBytes(o.buildCacheSize || 0) : '—';
    $('#docker-build-foot').textContent = o.running ? `可回收 ${fmtBytes(o.buildCacheReclaimable || 0)}` : '—';
    $('#docker-vm-foot').textContent = o.vmDiskSize > 0 ? `虚拟磁盘占用 ${fmtBytes(o.vmDiskSize)}` : '镜像/容器/缓存';

    const offline = $('#docker-offline');
    const active = $('#docker-active');
    $('#docker-prune-builder').disabled = !o.running;
    $('#docker-prune-system').disabled = !o.running;

    if (!o.running) {
      offline.hidden = false;
      active.hidden = true;
      $('#docker-offline-title').textContent = o.installed ? 'Docker Daemon 未运行' : '未检测到 Docker';
      $('#docker-offline-sub').textContent = o.errorMessage || '请先启动 Docker Desktop 后再查看和清理镜像、容器与构建缓存。';
      $('#docker-start-app').hidden = !o.hasDockerApp;
      return;
    }

    offline.hidden = true;
    active.hidden = false;

    const q = (state.query || '').trim().toLowerCase();

    // 1. 镜像
    const rawImgs = (o.images || []).filter((m) => !q || m.repository.toLowerCase().includes(q) || m.tag.toLowerCase().includes(q) || m.id.toLowerCase().includes(q));
    const imgs = sortList(rawImgs, state.docker.imgSort, {
      name: (m) => `${m.repository}:${m.tag}`,
      size: (m) => m.size || 0,
    });
    patchKeyedRows($('#docker-images-body'), imgs, {
      animateRemove: !!opts.animateRemove,
      emptyHtml: '没有匹配的 Docker 镜像',
      getKey: (m) => m.id,
      getSig: (m) => `${m.repository}|${m.tag}|${m.size}|${m.inUse ? 1 : 0}|${m.dangling ? 1 : 0}`,
      buildRowHtml: (m) => {
        const shortId = m.id.replace(/^sha256:/, '').slice(0, 12);
        const statusBadge = m.inUse
          ? '<span class="badge blue">使用中</span>'
          : (m.dangling ? '<span class="badge orange">悬空镜像</span>' : '<span class="badge green">未占用</span>');
        return `
          <div class="docker-row">
            <div class="apps-name-wrap">
              <div class="apps-name" title="${esc(m.repository)}:${esc(m.tag)}">${esc(m.repository)}:<span style="color:var(--text-3)">${esc(m.tag)}</span></div>
            </div>
            <div class="npm-hash mono">${esc(shortId)}</div>
            <div class="clean-size">${m.size > 0 ? fmtBytes(m.size) : esc(m.sizeText)}</div>
            <div class="apps-meta">${esc(m.createdSince || '—')}</div>
            <div>${statusBadge}</div>
            <div class="apps-ops">
              <button class="pip-op-btn danger" data-docker-op="rmi" data-docker-target="${esc(m.id)}" data-docker-label="${esc(m.repository + ':' + m.tag)}" ${m.inUse ? 'disabled title="有容器正在引用该镜像"' : ''}>删除</button>
            </div>
          </div>`;
      },
    });

    // 2. 容器
    const rawCtrs = (o.containers || []).filter((c) => !q || c.name.toLowerCase().includes(q) || c.image.toLowerCase().includes(q) || c.id.toLowerCase().includes(q));
    const ctrs = sortList(rawCtrs, state.docker.ctrSort, {
      name: (c) => c.name,
      size: (c) => c.size || 0,
    });
    patchKeyedRows($('#docker-containers-body'), ctrs, {
      animateRemove: !!opts.animateRemove,
      emptyHtml: '没有匹配的 Docker 容器',
      getKey: (c) => c.id,
      getSig: (c) => `${c.name}|${c.state}|${c.status}|${c.size}`,
      buildRowHtml: (c) => {
        const isRunning = c.state === 'running';
        const statusBadge = isRunning
          ? '<span class="badge green">运行中</span>'
          : '<span class="badge gray">已停止</span>';
        return `
          <div class="docker-row">
            <div class="apps-name-wrap">
              <div class="apps-name" title="${esc(c.name)}">${esc(c.name)}</div>
              <div class="apps-meta" title="${esc(c.image)}">${esc(c.image)}</div>
            </div>
            <div class="npm-hash mono">${esc(c.id.slice(0, 12))}</div>
            <div class="clean-size" title="${esc(c.sizeText)}">${c.size > 0 ? fmtBytes(c.size) : '0 B'}</div>
            <div class="apps-meta" title="${esc(c.status)}">${esc(c.status || c.state)}</div>
            <div>${statusBadge}</div>
            <div class="apps-ops">
              ${isRunning
                ? `<button class="pip-op-btn" data-docker-op="stop" data-docker-target="${esc(c.id)}" data-docker-label="${esc(c.name)}">停止</button>`
                : `<button class="pip-op-btn danger" data-docker-op="rm" data-docker-target="${esc(c.id)}" data-docker-label="${esc(c.name)}">删除</button>`}
            </div>
          </div>`;
      },
    });

    // 3. 数据卷
    const rawVols = (o.volumes || []).filter((v) => !q || v.name.toLowerCase().includes(q));
    const vols = sortList(rawVols, state.docker.volSort, {
      name: (v) => v.name,
      size: (v) => v.size || 0,
    });
    patchKeyedRows($('#docker-volumes-body'), vols, {
      animateRemove: !!opts.animateRemove,
      emptyHtml: '没有匹配的 Docker 数据卷',
      getKey: (v) => v.name,
      getSig: (v) => `${v.size}|${v.links}`,
      buildRowHtml: (v) => {
        const inUse = v.links > 0;
        return `
          <div class="docker-row docker-vol-row">
            <div class="apps-name-wrap">
              <div class="apps-name mono" title="${esc(v.name)}">${esc(v.name)}</div>
            </div>
            <div class="apps-meta">${esc(v.driver)}</div>
            <div class="clean-size">${v.size >= 0 ? fmtBytes(v.size) : '—'}</div>
            <div>${inUse ? `<span class="badge blue">引用 ${v.links}</span>` : '<span class="badge green">未挂载</span>'}</div>
            <div class="apps-ops">
              <button class="pip-op-btn danger" data-docker-op="volumeRm" data-docker-target="${esc(v.name)}" data-docker-label="${esc(v.name)}" ${inUse ? 'disabled title="仍有容器挂载此数据卷"' : ''}>删除</button>
            </div>
          </div>`;
      },
    });
  }

  function runDockerConfirmAction(op, target, label) {
    if (state.busy) return;
    const titles = {
      rmi: `删除镜像 ${label}`,
      rm: `删除容器 ${label}`,
      stop: `停止容器 ${label}`,
      volumeRm: `删除数据卷 ${label}`,
      builderPrune: '清理 Docker 构建缓存',
      systemPrune: '一键清理 Docker 悬空资源',
    };
    const cmds = {
      rmi: `docker rmi ${target}`,
      rm: `docker rm ${target}`,
      stop: `docker stop ${target}`,
      volumeRm: `docker volume rm ${target}`,
      builderPrune: 'docker builder prune -f',
      systemPrune: 'docker system prune -f',
    };
    const notes = {
      volumeRm: '数据卷中可能保存了数据库等持久化数据，删除后不可恢复。',
      systemPrune: '将清理所有已停止的容器、未使用的网络、悬空镜像及构建缓存（不会删除命名数据卷）。',
      builderPrune: '仅清理 BuildKit 构建缓存，不影响现有镜像和容器。',
    };

    showModal({
      title: titles[op] || 'Docker 操作',
      sub: cmds[op] || '',
      body: `
        <div class="impact-row"><span class="label">执行命令</span><span class="value mono">${esc(cmds[op] || '')}</span></div>
        ${notes[op] ? `<div class="notice ${op === 'volumeRm' ? 'warn' : 'info'}" style="margin-top:10px">${notes[op]}</div>` : ''}
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn ${op === 'stop' ? 'primary' : 'danger'}" id="modal-confirm">确认执行</button>`,
    });
    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-confirm').addEventListener('click', async () => {
      state.busy = true;
      closeModal();
      showModal({
        title: `正在执行：${titles[op] || op}`,
        sub: cmds[op] || '',
        body: '<div class="log-view" id="log-view"></div>',
        actions: '<button class="btn ghost" id="modal-close-log" disabled>执行中…</button>',
        dismissible: false,
      });
      const logView = $('#log-view');
      const append = (text, cls) => {
        const line = document.createElement('div');
        line.className = 'log-line' + (cls ? ` ${cls}` : '');
        line.textContent = text;
        logView.appendChild(line);
        logView.scrollTop = logView.scrollHeight;
      };
      const finishBtn = $('#modal-close-log');

      try {
        const res = await call('dockerAction', { op, target: target || '' }, (payload) => {
          if (payload && payload.line) append(payload.line, payload.line.startsWith('$ ') ? 'cmd' : '');
        });
        if (res && res.code === 0) {
          append('✓ 执行完成', 'ok');
          setStatus('Docker 清理完成', 'ok');
          finishBtn.disabled = false;
          finishBtn.textContent = '完成';
          finishBtn.addEventListener('click', closeModal);
          setTimeout(async () => {
            closeModal();
            await loadDockerOverview({ animateRemove: op !== 'stop' });
          }, 450);
        } else {
          append(`✗ 操作失败，退出码 ${res ? res.code : 1}`, 'err');
          setStatus('Docker 操作失败', 'error');
          finishBtn.disabled = false;
          finishBtn.textContent = '关闭';
          finishBtn.addEventListener('click', closeModal);
        }
      } catch (err) {
        append(`✗ ${err.message}`, 'err');
        setStatus('Docker 操作失败', 'error');
        finishBtn.disabled = false;
        finishBtn.textContent = '关闭';
        finishBtn.addEventListener('click', closeModal);
      } finally {
        state.busy = false;
      }
    });
  }

  /* ---------------- npm / 工具缓存 ---------------- */

  async function loadNpmOverview(opts = {}) {
    const { animateRemove = false } = opts;
    const npxBody = $('#npm-npx-body');
    const dataBody = $('#npm-data-body');
    const activeBody = state.npm.tab === 'data' ? dataBody : npxBody;
    const isInitial = !state.npm.loaded;
    await runProgressiveStream({
      action: 'npmOverview',
      args: {},
      body: activeBody,
      showLoading: true,
      loadingText: isInitial ? '正在扫描 npm 缓存…' : '正在刷新缓存列表…',
      busyStatus: '正在扫描 npm / npx 缓存…',
      failLabel: '读取 npm 失败',
      onComplete: async (data) => {
        state.npm.overview = data;
        state.npm.loaded = true;
        renderNpmOverview({ animateRemove });
        const gitnexus = await call('npmGitnexusData');
        state.npm.data = gitnexus || [];
        renderNpmData({ animateRemove });
        renderOverview();
        setStatus(`npm 缓存已就绪（${(data.npxEntries || []).length} 个 npx 缓存）`, 'ok');
      },
      onErrorFallback: (targetBody, err) => {
        if (!state.npm.loaded) {
          targetBody.innerHTML = `<div class="pip-loading">${esc(err.message)}</div>`;
        } else {
          toast(err.message);
        }
      }
    });
  }

  function renderNpmOverview(opts = {}) {
    const o = state.npm.overview;
    if (!o) return;
    $('#npm-npx-total').textContent = fmtBytes(o.npxTotal || 0);
    $('#npm-npx-count').textContent = `${(o.npxEntries || []).length} 个工具缓存`;
    $('#npm-cacache').textContent = fmtBytes(o.cacacheSize || 0);
    $('#npm-global-path').textContent = (o.globalPrefix || '—').replace(/^\/Users\/[^/]+/, '~');
    $('#npm-global-note').textContent = o.globalProtected ? '受保护：TeleAgent 运行时' : (o.globalNote || '');

    const body = $('#npm-npx-body');
    const rawEntries = o.npxEntries || [];
    const entries = sortList(rawEntries, state.npm.npxSort, {
      name: (e) => (e.packages.length ? e.packages.join(', ') : e.description),
      size: (e) => e.size || 0,
      time: (e) => e.modifiedAt || 0,
    });
    const maxSize = Math.max(1, ...entries.map((e) => e.size || 0));

    patchKeyedRows(body, entries, {
      animateRemove: !!opts.animateRemove,
      emptyHtml: 'npx 缓存为空',
      getKey: (e) => e.hash,
      getSig: (e) => `${e.size}|${e.modifiedAt || 0}|${maxSize}`,
      buildRowHtml: (e) => `
        <div class="npm-row">
          <div>
            <div class="npm-pkg-name" title="${esc(e.description)}">${esc(e.packages.length ? e.packages.join(', ') : e.description)}</div>
            <div class="npm-pkg-sub">${e.size > 0 ? '占比条' : ''}</div>
          </div>
          <div class="npm-size">${fmtBytes(e.size)}<div class="size-bar" style="margin-top:3px"><span style="width:${Math.sqrt(e.size / maxSize) * 100}%"></span></div></div>
          <div class="npm-time">${fmtDate(e.modifiedAt)}</div>
          <div class="npm-hash mono" title="${esc(e.hash)}">${esc(e.hash)}</div>
          <div class="pip-ops"><button class="pip-op-btn danger" data-npx-del="${esc(e.hash)}">删除</button></div>
        </div>`,
    });
  }

  function renderNpmData(opts = {}) {
    const body = $('#npm-data-body');
    const list = sortList(state.npm.data || [], state.npm.dataSort, {
      name: (e) => e.projectName,
      size: (e) => e.size || 0,
      time: (e) => e.indexedAt || '',
    });

    patchKeyedRows(body, list, {
      animateRemove: !!opts.animateRemove,
      emptyHtml: '未发现工具数据目录（如 ~/.gitnexus/registry.json 不存在则为空）',
      getKey: (e) => e.projectPath,
      getSig: (e) => `${e.size}|${e.indexedAt || ''}|${e.valid ? 1 : 0}`,
      buildRowHtml: (e) => `
        <div class="npm-row">
          <div>
            <div class="npm-pkg-name">${esc(e.projectName)}${e.indexedAt ? (e.valid ? '' : ' <span class="badge orange">项目已不存在</span>') : ' <span class="badge blue">未注册</span>'}</div>
            <div class="npm-pkg-sub" title="${esc(e.projectPath)}">${esc(e.projectPath.replace(/^\/Users\/[^/]+/, '~'))}${e.indexedAt ? '' : ' · 未在 gitnexus 注册表中，删除无注册表影响'}</div>
          </div>
          <div class="npm-size">${fmtBytes(e.size)}</div>
          <div class="npm-time">${esc(e.indexedAt || '—')}</div>
          <div class="npm-hash mono" title="${esc(e.dataDir)}">${esc(e.dataDir.replace(/^\/Users\/[^/]+/, '~'))}</div>
          <div class="pip-ops"><button class="pip-op-btn danger" data-gnx-del="${esc(e.projectPath)}">删除</button></div>
        </div>`,
    });
  }

  function findGitnexusEntry(projectPath) {
    return state.npm.data.find((e) => e.projectPath === projectPath);
  }

  function beginDeleteNpx(hash) {
    const entry = (state.npm.overview ? state.npm.overview.npxEntries : []).find((e) => e.hash === hash);
    if (!entry || state.busy) return;
    const label = entry.packages.length ? entry.packages.join(', ') : entry.description;

    showModal({
      title: '删除 npx 缓存',
      sub: '可再生缓存，删除后 npx 下次运行时自动重新下载',
      body: `
        <div class="impact-row"><span class="label">工具</span><span class="value">${esc(label)}</span></div>
        <div class="impact-row"><span class="label">释放空间</span><span class="value big">${fmtBytes(entry.size)}</span></div>
        <div class="impact-row"><span class="label">缓存目录</span><span class="value mono">~/.npm/_npx/${esc(entry.hash)}</span></div>
        <div class="notice info" style="margin-top:10px">这只是 npx 的运行副本，不影响任何已安装软件；下次 npx 运行该工具会重新下载。</div>
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn danger" id="modal-confirm">删除</button>`,
    });
    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-confirm').addEventListener('click', () => executeNpmAction('npmDeleteNpx', { hash }, label, '删除'));
  }

  function beginDeleteGitnexus(projectPath) {
    const entry = findGitnexusEntry(projectPath);
    if (!entry || state.busy) return;

    showModal({
      title: `删除 ${entry.projectName} 的索引数据`,
      sub: 'gitnexus 在该项目生成的 .gitnexus 目录',
      body: `
        <div class="impact-row"><span class="label">释放空间</span><span class="value big">${fmtBytes(entry.size)}</span></div>
        <div class="impact-row"><span class="label">数据目录</span><span class="value mono">${esc(entry.dataDir.replace(/^\/Users\/[^/]+/, '~'))}</span></div>
        <div class="impact-row"><span class="label">注册表</span><span class="value">删除前自动备份并同步反注册</span></div>
        <div class="notice warn" style="margin-top:10px">删除后该项目如需再用 gitnexus 查询，需重新 analyze 重建索引（大项目可能需要几分钟）。项目本身不受影响。</div>
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn danger" id="modal-confirm">删除</button>`,
    });
    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-confirm').addEventListener('click', () => executeNpmAction('npmDeleteGitnexus', { entry }, `gitnexus · ${entry.projectName}`, '删除索引'));
  }

  function beginCleanCacache() {
    if (state.busy) return;
    const size = state.npm.overview ? state.npm.overview.cacacheSize : 0;
    showModal({
      title: '清理 npm 下载缓存',
      sub: 'npm 官方命令：npm cache clean --force',
      body: `
        <div class="impact-row"><span class="label">当前下载缓存</span><span class="value big">${fmtBytes(size)}</span></div>
        <div class="notice info" style="margin-top:10px">下载缓存是 npm 安装包的留存副本，清理后 npx / npm install 需要时重新下载。</div>
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn primary" id="modal-confirm">执行清理</button>`,
    });
    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-confirm').addEventListener('click', () => executeNpmAction('npmCleanCacache', {}, 'npm 下载缓存', '清理', true));
  }

  async function executeNpmAction(action, args, label, verb, keepLog) {
    state.busy = true;
    closeModal();

    showModal({
      title: `正在${verb}：${label}`,
      sub: action === 'npmCleanCacache' ? 'npm cache clean' : '本地文件操作',
      body: '<div class="log-view" id="log-view"></div>',
      actions: '<button class="btn ghost" id="modal-close-log" disabled>执行中…</button>',
      dismissible: false,
    });

    const logView = $('#log-view');
    const append = (text, cls) => {
      const line = document.createElement('div');
      line.className = 'log-line' + (cls ? ` ${cls}` : '');
      line.textContent = text;
      logView.appendChild(line);
      logView.scrollTop = logView.scrollHeight;
    };

    const finishBtn = $('#modal-close-log');
    const retryBtnId = 'modal-retry';
    let retryBtn = document.getElementById(retryBtnId);

    try {
      const result = await call(action, args, (payload) => {
        if (payload && payload.line) append(payload.line, payload.line.startsWith('$ ') ? 'cmd' : '');
      });
      if (result.code === 0) {
        append(`✓ ${verb}完成`, 'ok');
        setStatus(`${label} 已${verb}`, 'ok');
        finishBtn.disabled = false;
        finishBtn.textContent = '完成';
        finishBtn.addEventListener('click', closeModal);
        setTimeout(async () => {
          closeModal();
          await loadNpmOverview({ animateRemove: true });
        }, 420);
      } else {
        append(`✗ 失败，退出码 ${result.code}`, 'err');
        setStatus(`${verb}失败`, 'error');
        finishBtn.disabled = false;
        finishBtn.textContent = '关闭';
        finishBtn.addEventListener('click', closeModal);
      }
    } catch (err) {
      append(`✗ ${err.message}`, 'err');
      setStatus(`${verb}失败`, 'error');
      finishBtn.disabled = false;
      finishBtn.textContent = '关闭';
      finishBtn.addEventListener('click', closeModal);
    } finally {
      state.busy = false;
    }
  }

  /* ---------------- 清理 ---------------- */

  async function openCleanup() {
    if (state.busy) return;
    setStatus('正在检查可清理内容…', 'busy');

    let preview;
    try {
      preview = await call('previewCleanup');
    } catch (err) {
      setStatus('检查失败', 'error');
      toast(err.message);
      return;
    }

    const autoList = preview.autoremoveFormulae || [];

    showModal({
      title: '清理缓存与孤立依赖',
      sub: 'brew cleanup 删除旧版本与下载缓存；brew autoremove 删除无人依赖的包',
      body: `
        <div class="impact-row"><span class="label">下载缓存占用</span><span class="value big">${fmtBytes(preview.cacheSize)}</span></div>
        <div class="impact-row"><span class="label">孤立依赖</span><span class="value">${autoList.length ? `${autoList.length} 个 · ${fmtBytes(preview.autoremoveSize)}` : '无'}</span></div>
        ${autoList.length ? `<div class="orphan-list">${autoList.slice(0, 30).map((d) => `<span class="dep-chip">${esc(d)}</span>`).join('')}</div>` : ''}
        ${(preview.skippedFormulae && preview.skippedFormulae.length)
          ? `<div class="notice info" style="margin-top:10px">已自动跳过 ${preview.skippedFormulae.length} 个基础组件（${esc(preview.skippedFormulae.slice(0, 6).join('、'))}），不会删除。</div>`
          : ''}
        <div class="detail-label" style="margin-top:16px">cleanup 预览</div>
        <div class="code-line" style="max-height:120px;overflow:auto;white-space:pre-wrap">${esc(preview.cleanupOutput || '无输出')}</div>
        <div class="detail-label" style="margin-top:12px">autoremove 预览</div>
        <div class="code-line" style="max-height:120px;overflow:auto;white-space:pre-wrap">${esc(preview.autoremoveOutput || '无输出')}</div>
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn primary" id="modal-run">执行清理</button>`,
    });

    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-run').addEventListener('click', executeCleanup);
  }

  async function executeCleanup() {
    state.busy = true;
    closeModal();

    showModal({
      title: '正在清理',
      sub: '先执行 brew cleanup，再执行 brew autoremove',
      body: '<div class="log-view" id="log-view"></div>',
      actions: '<button class="btn ghost" id="modal-close-log" disabled>执行中…</button>',
      dismissible: false,
    });

    const logView = $('#log-view');
    const append = (text, cls) => {
      const line = document.createElement('div');
      line.className = 'log-line' + (cls ? ` ${cls}` : '');
      line.textContent = text;
      logView.appendChild(line);
      logView.scrollTop = logView.scrollHeight;
    };

    setStatus('正在清理缓存…', 'busy');

    const finish = (message, mode) => {
      append(message, mode === 'error' ? 'err' : 'ok');
      setStatus(mode === 'error' ? '清理未完全成功' : '清理完成，正在刷新…', mode === 'error' ? 'error' : 'ok');
      const btn = $('#modal-close-log');
      btn.disabled = false;
      btn.textContent = '完成';
      btn.addEventListener('click', closeModal);
    };

    try {
      const r1 = await call('cleanup', {}, (payload) => {
        if (payload && payload.line) append(payload.line, payload.line.startsWith('$ ') ? 'cmd' : '');
      });
      const r2 = await call('autoremove', {}, (payload) => {
        if (payload && payload.line) append(payload.line, payload.line.startsWith('$ ') ? 'cmd' : '');
      });
      const ok = (!r1 || r1.code === 0) && (!r2 || r2.code === 0);
      if (ok) {
        finish('✓ 清理完成', 'ok');
        setTimeout(async () => {
          closeModal();
          try { await scan({ animateRemove: true }); } catch (e) { toast(e.message); }
        }, 500);
      } else {
        finish('✗ 部分清理未能完成，请查看上方日志', 'error');
      }
    } catch (err) {
      finish(`✗ ${err.message}`, 'error');
    } finally {
      state.busy = false;
    }
  }

  /* ---------------- 综合垃圾清理视图 ---------------- */

  function cleanCategoryLabel(cat) {
    switch (cat) {
      case 'brew': return 'Homebrew';
      case 'apps':
      case 'browser':
      case 'social': return '应用缓存';
      case 'system': return '系统与开发';
      case 'downloads': return '下载文件夹';
      default: return cat;
    }
  }

  // 全应用顶层通用流式扫描组件：统一处理前序取消、代际防脏覆盖、骨架首屏、增量进度推送与状态收尾
  async function runProgressiveStream({
    action,
    args = {},
    body,
    isScanning = () => false,
    setScanning = () => {},
    cancelAction = null,
    showLoading = true,
    loadingText = '正在扫描…',
    busyStatus = '正在扫描…',
    progressLabel = '正在并发计量',
    failLabel = '扫描失败',
    onEvent,
    onSkeleton,
    onProgress,
    onComplete,
    onErrorFallback
  }) {
    const targetBody = body || $('#clean-table-body');
    if (cancelAction && isScanning()) {
      call(cancelAction).catch(() => {});
    }
    setScanning(true);
    if (showLoading) {
      setListLoading(targetBody, true, loadingText);
    }
    if (busyStatus) setStatus(busyStatus, 'busy');
    try {
      let streamGen = 0;
      const data = await call(action, args, (ev) => {
        if (!ev || typeof ev !== 'object') return;
        if (ev.generation && ev.generation < streamGen) return;
        if (ev.generation) streamGen = ev.generation;
        if (onEvent) {
          onEvent(ev);
          return;
        }
        if (ev.phase === 'skeleton') {
          setListLoading(targetBody, false);
          onSkeleton && onSkeleton(ev);
          renderCleanView();
          setStatus(`发现 ${ev.total || 0} 项候选，${progressLabel}…`, 'busy');
        } else if (ev.phase === 'progress') {
          const changed = onProgress ? onProgress(ev) : false;
          if (changed) renderCleanView();
          setStatus(`${progressLabel} (${ev.done || 0}/${ev.total || 0})…`, 'busy');
        }
      });
      if (data && data.cancelled) return;
      if (onComplete) await onComplete(data);
    } catch (err) {
      if (onErrorFallback) {
        onErrorFallback(targetBody, err);
      } else {
        toast(`${failLabel}：${err.message}`);
      }
      setStatus(failLabel, 'error');
    } finally {
      setScanning(false);
      if (showLoading) setListLoading(targetBody, false);
    }
  }

  function runProgressiveCleanScan(cfg) {
    return runProgressiveStream({ body: $('#clean-table-body'), ...cfg });
  }

  // 顶层统一刷新出口：所有业务视图（Homebrew / 桌面应用 / 垃圾清理+Git / Docker / pip / npm）共用统一分派
  async function refreshActiveView(opts = {}) {
    switch (state.view) {
      case 'npm': return refreshNpm();
      case 'pip': return refreshPip();
      case 'apps': return loadDesktopApps({ label: '正在刷新应用列表…', ...opts });
      case 'clean': return loadCleanActiveTab({ force: true, ...opts });
      case 'docker': return loadDockerOverview(opts);
      case 'memory': return loadMemorySnapshot();
      default: return scan(opts);
    }
  }
  async function loadCleanActiveTab(opts = {}) {
    if (state.clean.cat === 'git' && !opts.includeDownloads) {
      return loadGitScan(opts);
    }
    return loadCleanScan(opts);
  }

  async function loadCleanScan(opts = {}) {
    const { animateRemove = false, includeDownloads = false } = opts;
    const wantDownloads = Boolean(includeDownloads || state.clean.cat === 'downloads' || state.clean.downloadsIncluded);
    const scanArgs = { includeDownloads: wantDownloads };
    try {
      const rawRoots = JSON.parse(localStorage.getItem('brewManager.cleanWorkspaceRoots') || 'null');
      if (Array.isArray(rawRoots) && rawRoots.length) scanArgs.workspaceRoots = rawRoots;
      const rawPlugins = JSON.parse(localStorage.getItem('brewManager.cleanEnabledPlugins') || 'null');
      if (Array.isArray(rawPlugins) && rawPlugins.length) scanArgs.enabledPlugins = rawPlugins;
    } catch (_) {}

    const isInitial = !state.clean.loaded;
    await runProgressiveCleanScan({
      action: 'cleanScan',
      args: scanArgs,
      isScanning: () => state.clean.scanning,
      setScanning: (v) => { state.clean.scanning = v; },
      cancelAction: 'cleanCancelScan',
      showLoading: true,
      loadingText: isInitial ? '正在扫描所有应用、浏览器与系统缓存…' : '正在刷新垃圾清理列表…',
      busyStatus: '正在扫描可清理缓存与孤立依赖…',
      progressLabel: '正在并发计量',
      failLabel: '扫描失败',
      onSkeleton: (ev) => {
        if (!Array.isArray(ev.skeletonItems)) return;
        state.clean.items = ev.skeletonItems;
        state.clean.loaded = true;
        state.clean.selected.clear();
        state.clean.expanded.clear();
        state.clean.appExpanded.clear();
        state.clean.children = {};
        state.clean.childSelected = {};
        hydrateCleanIcons();
      },
      onProgress: (ev) => {
        let changed = false;
        if (Array.isArray(ev.removedIds) && ev.removedIds.length) {
          const rem = new Set(ev.removedIds);
          state.clean.items = state.clean.items.filter((it) => !rem.has(it.id));
          changed = true;
        }
        if (ev.partialSizes) {
          for (const it of state.clean.items) {
            if (ev.partialSizes[it.id] != null) {
              it.size = ev.partialSizes[it.id];
              if (it.skipReason === '扫描中…') it.skipReason = null;
              changed = true;
            }
            if (ev.partialModifiedAt && ev.partialModifiedAt[it.id] != null) {
              it.modifiedAt = ev.partialModifiedAt[it.id];
              changed = true;
            }
          }
        }
        return changed;
      },
      onComplete: (data) => {
        const items = (data && data.items) || [];
        state.clean.items = items;
        state.clean.brewSkipped = (data && data.brewSkipped) || [];
        state.clean.downloadsIncluded = Boolean(data && data.downloadsIncluded);
        state.clean.diagnostics = {
          permissionDeniedCount: (data && data.permissionDeniedCount) || 0,
          permissionDeniedPaths: (data && data.permissionDeniedPaths) || [],
          datalessFileCount: (data && data.datalessFileCount) || 0,
          sharedCloneBytes: (data && data.sharedCloneBytes) || 0,
          scanDurationMs: (data && data.scanDurationMs) || 0
        };
        state.clean.loaded = true;
        state.clean.selected.clear();
        state.clean.expanded.clear();
        state.clean.appExpanded.clear();
        state.clean.children = {};
        state.clean.childSelected = {};
        renderCleanView({ animateRemove });
        renderOverview();
        hydrateCleanIcons();
        const d = state.clean.diagnostics;
        const diagParts = [];
        if (d.scanDurationMs > 0) diagParts.push(`${d.scanDurationMs}ms`);
        if (d.permissionDeniedCount > 0) diagParts.push(`${d.permissionDeniedCount} 个受限目录已跳过`);
        if (d.datalessFileCount > 0) diagParts.push(`${d.datalessFileCount} 个云占位符(0B)`);
        if (d.sharedCloneBytes > 0) diagParts.push(`含 APFS 共享克隆 ${fmtBytes(d.sharedCloneBytes)}`);
        const diagSuffix = diagParts.length ? ` · ${diagParts.join(' · ')}` : '';
        const statusEl = $('#status-text');
        if (statusEl) {
          statusEl.title = d.permissionDeniedPaths.length
            ? `权限受限目录样本：\n${d.permissionDeniedPaths.join('\n')}`
            : '';
        }
        setStatus(`扫描完成 · 安全可清 ${fmtBytes((data && data.totalSafeSize) || 0)}${diagSuffix}`, 'ok');
      },
      onErrorFallback: (body, err) => {
        if (!state.clean.items.length) {
          body.innerHTML = `<div class="pip-loading">扫描失败：${esc(err.message)}</div>`;
        } else {
          toast(`扫描失败：${err.message}`);
        }
      }
    });
  }

  async function hydrateCleanIcons() {
    const missing = [];
    const seen = new Set();
    for (const it of state.clean.items) {
      if (it.category !== 'apps' || !it.appId || it.appIcon || seen.has(it.appId)) continue;
      seen.add(it.appId);
      missing.push(it.appId);
    }
    if (!missing.length) return;
    try {
      const res = await call('cleanResolveIcons', { appIds: missing });
      const icons = (res && res.icons) || {};
      const keys = Object.keys(icons);
      if (!keys.length) return;
      for (const it of state.clean.items) {
        if (it.appId && icons[it.appId]) {
          it.appIcon = icons[it.appId];
        }
      }
      const body = $('#clean-table-body');
      if (!body) return;
      body.querySelectorAll('.clean-app-icon-fallback[data-icon-appid]').forEach((el) => {
        const aid = el.getAttribute('data-icon-appid');
        const src = aid && icons[aid];
        if (!src) return;
        const img = document.createElement('img');
        img.className = 'clean-app-icon';
        img.src = src;
        img.alt = '';
        el.replaceWith(img);
      });
    } catch (_) {
      // 图标异步补全失败时静默保留首字母占位，不影响主流程
    }
  }

  async function refreshCleanedItemsPartially(cleanedIds) {
    if (!cleanedIds || !cleanedIds.length) return;
    try {
      const data = await call('cleanRefreshItems', {
        ids: cleanedIds,
        expandedIds: Array.from(state.clean.expanded)
      });
      const updatedMap = new Map((data.updatedItems || []).map((it) => [it.id, it]));
      const removedSet = new Set(data.removedIds || []);
      const nextItems = [];
      for (const it of state.clean.items) {
        if (removedSet.has(it.id)) continue;
        if (updatedMap.has(it.id)) {
          const fresh = updatedMap.get(it.id);
          if (!fresh.appIcon && it.appIcon) fresh.appIcon = it.appIcon;
          nextItems.push(fresh);
        } else {
          nextItems.push(it);
        }
      }
      state.clean.items = nextItems;
      for (const id of cleanedIds) {
        state.clean.selected.delete(id);
        delete state.clean.childSelected[id];
        if (removedSet.has(id)) {
          state.clean.expanded.delete(id);
          delete state.clean.children[id];
        } else if (data.childrenByParentId && data.childrenByParentId[id]) {
          state.clean.children[id] = data.childrenByParentId[id];
        } else {
          delete state.clean.children[id];
        }
      }
      renderCleanView({ animateRemove: true });
      setStatus(`局部刷新完成 · 安全可清 ${fmtBytes(data.totalSafeSize || 0)}`, 'ok');
    } catch (_) {
      await loadCleanScan({ animateRemove: true });
    }
  }

  function cleanParentCheckState(it) {
    const kids = state.clean.children[it.id];
    const selKids = state.clean.childSelected[it.id];
    if (!kids || !kids.length || !selKids) {
      return state.clean.selected.has(it.id) ? 'checked' : 'none';
    }
    const cnt = kids.filter((c) => selKids.has(c.id)).length;
    if (cnt === 0) return 'none';
    if (cnt === kids.length) return 'checked';
    return 'indeterminate';
  }

  function cleanItemSelectedBytes(it) {
    const kids = state.clean.children[it.id];
    const selKids = state.clean.childSelected[it.id];
    if (kids && selKids) {
      return kids.filter((c) => selKids.has(c.id)).reduce((a, c) => a + Math.max(0, c.size || 0), 0);
    }
    return state.clean.selected.has(it.id) ? Math.max(0, it.size || 0) : 0;
  }

  async function toggleCleanExpand(id) {
    if (state.clean.expanded.has(id)) {
      state.clean.expanded.delete(id);
      renderCleanView();
      return;
    }
    state.clean.expanded.add(id);
    if (!state.clean.children[id]) {
      renderCleanView();
      try {
        const res = await call('cleanListChildren', { id });
        const kids = res.children || [];
        state.clean.children[id] = kids;
        const parentChecked = state.clean.selected.has(id);
        state.clean.childSelected[id] = new Set(parentChecked ? kids.map((c) => c.id) : []);
      } catch (err) {
        toast(`读取子目录失败：${err.message}`);
        state.clean.expanded.delete(id);
      }
    }
    renderCleanView();
  }

  function cleanFilteredItems() {
    const q = (state.query || '').trim().toLowerCase();
    return state.clean.items.filter((it) => {
      if (state.clean.cat !== 'all' && it.category !== state.clean.cat) return false;
      if (state.clean.cat === 'downloads' && state.clean.dlType !== 'all') {
        if (state.clean.dlType === 'recommend') {
          if (!it.recommended) return false;
        } else if (it.subType !== state.clean.dlType) {
          return false;
        }
      }
      if (!q) return true;
      const kids = state.clean.children[it.id] || [];
      return it.name.toLowerCase().includes(q)
        || (it.appName || '').toLowerCase().includes(q)
        || (it.appId || '').toLowerCase().includes(q)
        || (it.detail || '').toLowerCase().includes(q)
        || (it.path || '').toLowerCase().includes(q)
        || kids.some((c) => c.name.toLowerCase().includes(q));
    });
  }

  function cleanAppCheckState(appItems) {
    let checkedCnt = 0;
    let anySelected = false;
    for (const it of appItems) {
      const st = cleanParentCheckState(it);
      if (st === 'checked') {
        checkedCnt += 1;
        anySelected = true;
      } else if (st === 'indeterminate') {
        anySelected = true;
      }
    }
    if (!anySelected) return 'none';
    if (checkedCnt === appItems.length) return 'checked';
    return 'indeterminate';
  }

  function cleanGroupKey(it) {
    return it.displayGroup || it.appId || '';
  }

  function cleanGroupTitle(it) {
    return it.displayGroup || it.appName || '';
  }

  function buildCleanDisplayEntries(filtered) {
    const entries = [];
    const groupsByApp = new Map();
    for (const it of filtered) {
      const grpKey = cleanGroupKey(it);
      const grpTitle = cleanGroupTitle(it);
      if (grpKey && grpTitle) {
        let g = groupsByApp.get(grpKey);
        if (!g) {
          g = {
            kind: 'app',
            key: `app:${grpKey}`,
            appId: grpKey,
            appName: grpTitle,
            category: it.category,
            items: [],
            name: grpTitle,
            size: 0,
            date: 0,
          };
          groupsByApp.set(grpKey, g);
          entries.push(g);
        }
        g.items.push(it);
        g.size += Math.max(0, it.size || 0);
        g.date = Math.max(g.date, it.modifiedAt || 0);
      } else {
        entries.push({
          kind: 'item',
          key: it.id,
          item: it,
          name: it.name,
          size: Math.max(0, it.size || 0),
          date: it.modifiedAt || 0,
        });
      }
    }
    return state.clean.sort.key === 'none'
      ? entries
      : sortList(entries, state.clean.sort, {
          name: (e) => e.name,
          size: (e) => e.size,
          date: (e) => e.date,
        });
  }

  function buildCleanItemRowHtml(it, inGroup = false) {
    const pState = cleanParentCheckState(it);
    const chkCls = pState === 'checked' ? ' checked' : (pState === 'indeterminate' ? ' indeterminate' : '');
    let safetyBadge;
    if (it.isMountedImage) {
      safetyBadge = '<span class="badge orange" title="该磁盘映像当前已挂载，已锁定禁止清理">已挂载</span>';
    } else if (it.hasOpenFileHandle) {
      safetyBadge = '<span class="badge orange" title="检测到活跃进程正在读写该目录">文件占用中</span>';
    } else if (it.isRunning) {
      safetyBadge = '<span class="badge orange" title="该应用正在运行，建议关闭后再清理，已从一键推荐排除">运行中</span>';
    } else if (it.recommended) {
      safetyBadge = `<span class="badge blue" title="推荐指数 ${Math.round(it.score || 0)}/100">推荐清理</span>`;
    } else if (it.safety === 'safe') {
      const reason = it.skipReason || '安全可清';
      safetyBadge = `<span class="badge green" title="${esc(reason)}">${esc(reason)}</span>`;
    } else {
      const reason = it.skipReason || '请核对';
      safetyBadge = `<span class="badge orange" title="${esc(reason)}">${esc(reason)}</span>`;
    }
    const subLine = it.path
      ? `${it.detail} · ${it.path.replace(/^\/Users\/[^/]+/, '~')}`
      : it.detail;
    const canExpand = it.cleanKind === 'skeleton-leaf-clean' || it.cleanKind === 'trash-dir';
    const isExpanded = state.clean.expanded.has(it.id);

    let childrenHtml = '';
    if (canExpand && isExpanded) {
      const rawKids = state.clean.children[it.id];
      if (!rawKids) {
        childrenHtml = '<div class="clean-children"><div class="clean-child-row"><div></div><div class="apps-meta">正在读取子文件…</div></div></div>';
      } else if (!rawKids.length) {
        childrenHtml = '<div class="clean-children"><div class="clean-child-row"><div></div><div class="apps-meta">该目录为空</div></div></div>';
      } else {
        const sortedKids = state.clean.sort.key === 'none'
          ? rawKids
          : sortList(rawKids, state.clean.sort, {
              name: (c) => c.name,
              size: (c) => c.size || 0,
              date: (c) => c.modifiedAt || 0,
            });
        const selKids = state.clean.childSelected[it.id] || new Set();
        childrenHtml = `<div class="clean-children">${sortedKids.map((c) => `
          <div class="clean-child-row" data-clean-parent="${esc(it.id)}" data-clean-child="${esc(c.id)}">
            <div class="clean-col-check">
              <div class="checkbox${selKids.has(c.id) ? ' checked' : ''}${c.isProtectedObject ? ' disabled' : ''}" data-clean-child-check="${esc(c.id)}" data-clean-parent="${esc(it.id)}" ${c.isProtectedObject ? `title="${esc(c.skipReason || '已锁定')}"` : ''}></div>
            </div>
            <div class="apps-name-wrap">
              <div class="apps-name" title="${esc(c.path)}">${esc(c.name)}</div>
              ${c.skipReason ? `<div class="apps-meta">${esc(c.skipReason)}</div>` : ''}
            </div>
            <div><span class="badge gray">${c.isDir ? '子目录' : '文件'}</span></div>
            <div class="clean-size">${fmtBytes(c.size)}</div>
            <div class="clean-date">${fmtDate(c.modifiedAt)}</div>
            <div></div>
            <div class="clean-ops">
              <button class="pip-op-btn" data-clean-reveal="${esc(c.path)}" title="在访达中显示">定位</button>
            </div>
          </div>
        `).join('')}</div>`;
      }
    }

    const disclosureSvg = '<svg viewBox="0 0 10 10" width="10" height="10" aria-hidden="true"><path d="M3.2 1.8L7.2 5L3.2 8.2" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/></svg>';
    const showAppIcon = !inGroup && it.category === 'apps';
    const itemIconHtml = showAppIcon
      ? (it.appIcon
        ? `<img class="clean-app-icon" src="${it.appIcon}" alt="">`
        : `<div class="clean-app-icon-fallback" data-icon-appid="${esc(it.appId || '')}">${esc((it.appName || it.name || '?').slice(0, 1).toUpperCase())}</div>`)
      : '';

    return `
      <div class="clean-row-wrap" data-clean-wrap="${esc(it.id)}">
        <div class="clean-row" data-clean-id="${esc(it.id)}">
          <div class="clean-col-check">
            <div class="checkbox${chkCls}" data-clean-check="${esc(it.id)}"></div>
          </div>
          <div class="apps-name-wrap">
            <div class="clean-name-line">
              ${canExpand
                ? `<button class="clean-disclosure-btn${isExpanded ? ' expanded' : ''}" data-clean-expand="${esc(it.id)}" title="${isExpanded ? '收起下级目录' : '展开勾选下级目录/文件'}">${disclosureSvg}</button>`
                : '<span class="clean-disclosure-spacer"></span>'}
              ${itemIconHtml}
              <div class="apps-name" title="${esc(it.name)}">${esc(it.name)}</div>
              ${canExpand
                ? `<button class="clean-subhint-pill${isExpanded ? ' active' : ''}" data-clean-expand="${esc(it.id)}" title="${isExpanded ? '收起下级目录' : '点击展开下级目录/文件'}">${isExpanded ? '收起明细' : '子目录'}</button>`
                : ''}
            </div>
            <div class="apps-meta" title="${esc(subLine)}">${esc(subLine)}</div>
          </div>
          <div><span class="badge gray">${cleanCategoryLabel(it.category)}</span></div>
          <div class="clean-size">${fmtBytes(it.size)}</div>
          <div class="clean-date">${fmtDate(it.modifiedAt)}</div>
          <div>${safetyBadge}</div>
          <div class="clean-ops">
            ${it.path ? `<button class="pip-op-btn" data-clean-reveal="${esc(it.path)}" title="在访达中显示">定位</button>` : ''}
          </div>
        </div>
        ${childrenHtml}
      </div>`;
  }

  function buildCleanAppGroupHtml(group, isExpanded) {
    const chkState = cleanAppCheckState(group.items);
    const chkCls = chkState === 'checked' ? ' checked' : (chkState === 'indeterminate' ? ' indeterminate' : '');
    let selCount = 0;
    let selBytes = 0;
    let hasSafe = false;
    let hasCaution = false;
    let hasRunning = false;
    let hasRecommended = false;
    for (const it of group.items) {
      if (it.safety === 'safe') hasSafe = true;
      else hasCaution = true;
      if (it.isRunning) hasRunning = true;
      if (it.recommended) hasRecommended = true;
      if (cleanParentCheckState(it) !== 'none') {
        selCount += 1;
        selBytes += cleanItemSelectedBytes(it);
      }
    }
    let safetyBadge;
    if (hasRunning) {
      safetyBadge = '<span class="badge orange" title="应用运行中，已从一键推荐排除">运行中</span>';
    } else if (hasSafe && hasCaution) {
      safetyBadge = '<span class="badge orange">含需核对</span>';
    } else if (hasRecommended) {
      safetyBadge = '<span class="badge blue">推荐清理</span>';
    } else if (hasSafe) {
      safetyBadge = '<span class="badge green">安全可清</span>';
    } else {
      safetyBadge = '<span class="badge orange">请核对</span>';
    }
    const isSysLogs = group.appId === 'group:sys-logs';
    const unitLabel = isSysLogs ? '个应用日志' : '项缓存';
    const metaText = selCount > 0
      ? `共 ${group.items.length} ${unitLabel} · 已选 ${selCount} 项（${fmtBytes(selBytes)}）`
      : (isSysLogs
        ? `共 ${group.items.length} 个应用日志 · 点击展开勾选具体应用`
        : `共 ${group.items.length} 项缓存 · 点击展开逐项勾选`);

    let itemsHtml = '';
    if (isExpanded) {
      const sortedItems = state.clean.sort.key === 'none'
        ? group.items
        : sortList(group.items, state.clean.sort, {
            name: (it) => it.name,
            size: (it) => it.size || 0,
            date: (it) => it.modifiedAt || 0,
          });
      itemsHtml = `<div class="clean-app-items">${sortedItems.map((it) => buildCleanItemRowHtml(it, true)).join('')}</div>`;
    }

    const disclosureSvg = '<svg viewBox="0 0 10 10" width="10" height="10" aria-hidden="true"><path d="M3.2 1.8L7.2 5L3.2 8.2" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/></svg>';
    const groupIcon = group.items.find((x) => x.appIcon)?.appIcon || null;
    const showGroupIcon = !isSysLogs && group.category === 'apps';
    const groupIconHtml = showGroupIcon
      ? (groupIcon
        ? `<img class="clean-app-icon" src="${groupIcon}" alt="">`
        : `<div class="clean-app-icon-fallback" data-icon-appid="${esc(group.appId || '')}">${esc((group.appName || '?').slice(0, 1).toUpperCase())}</div>`)
      : '';

    return `
      <div class="clean-app-wrap" data-clean-app="${esc(group.appId)}">
        <div class="clean-row clean-app-row" data-clean-app-row="${esc(group.appId)}">
          <div class="clean-col-check">
            <div class="checkbox${chkCls}" data-clean-app-check="${esc(group.appId)}"></div>
          </div>
          <div class="apps-name-wrap">
            <div class="clean-name-line">
              <button class="clean-disclosure-btn${isExpanded ? ' expanded' : ''}" data-clean-app-expand="${esc(group.appId)}" title="${isExpanded ? '收起应用缓存列表' : '展开应用缓存列表'}">${disclosureSvg}</button>
              ${groupIconHtml}
              <div class="apps-name" title="${esc(group.appName)}">${esc(group.appName)}</div>
              <span class="clean-count-pill">${group.items.length} 项</span>
            </div>
            <div class="apps-meta">${esc(metaText)}</div>
          </div>
          <div><span class="badge gray">${cleanCategoryLabel(group.category)}</span></div>
          <div class="clean-size">${fmtBytes(group.size)}</div>
          <div class="clean-date">${fmtDate(group.date || null)}</div>
          <div>${safetyBadge}</div>
          <div class="clean-ops">
            <button class="clean-app-clean-btn" data-clean-app-run="${esc(group.appId)}" title="仅清理该应用缓存">清理</button>
          </div>
        </div>
        ${itemsHtml}
      </div>`;
  }

  function gitCutoffSeconds(range) {
    switch (range) {
      case '7d': return 7 * 86400;
      case '30d': return 30 * 86400;
      case '90d': return 90 * 86400;
      case '365d': return 365 * 86400;
      default: return 0;
    }
  }

  function gitFilteredRepos() {
    const q = (state.query || '').trim().toLowerCase();
    const cutoff = gitCutoffSeconds(state.clean.git.range);
    const now = Date.now() / 1000;
    const list = (state.clean.git.repos || []).filter((r) => {
      if (q && !(r.name.toLowerCase().includes(q) || r.path.toLowerCase().includes(q) || (r.branch || '').toLowerCase().includes(q))) {
        return false;
      }
      if (cutoff > 0) {
        const ts = r.lastCommitAt || r.modifiedAt || now;
        if ((now - ts) < cutoff) return false;
      }
      return true;
    });
    return state.clean.sort.key === 'none'
      ? list
      : sortList(list, state.clean.sort, {
          name: (r) => r.name,
          size: (r) => r.gitSize || 0,
          date: (r) => r.lastCommitAt || r.modifiedAt || 0,
        });
  }

  function renderGitFoldersBar() {
    const el = $('#clean-git-folders');
    if (!el) return;
    const isGit = state.clean.cat === 'git';
    el.hidden = !isGit;
    if (!isGit) return;
    const defs = state.clean.git.defaultFolders || [];
    const cust = state.clean.git.customFolders || [];
    const chips = [
      ...defs.map((p) => `<span class="clean-git-chip" title="${esc(p)}">${esc(p.replace(/^\/Users\/[^/]+/, '~'))}</span>`),
      ...cust.map((p) => `<span class="clean-git-chip custom" title="${esc(p)}">${esc(p.replace(/^\/Users\/[^/]+/, '~'))} <button class="clean-git-chip-rm" data-git-rm-folder="${esc(p)}" title="移除自定义目录">×</button></span>`)
    ];
    el.innerHTML = chips.length
      ? `<span class="clean-git-chip-label">扫描目录：</span>${chips.join('')}`
      : '<span class="clean-git-chip-label">未检测到默认代码目录，请点击右上角「+ 添加项目目录」</span>';
  }

  async function loadGitScan(opts = {}) {
    const { force = false } = opts;
    const isInitial = !state.clean.git.loaded;
    await runProgressiveCleanScan({
      action: 'gitScan',
      args: { force },
      isScanning: () => Boolean(state.clean.git.scanning),
      setScanning: (v) => { state.clean.git.scanning = v; },
      cancelAction: 'cancelGitScan',
      showLoading: state.clean.cat === 'git',
      loadingText: isInitial ? '正在搜索本地 Git 项目缓存…' : '正在重新扫描 Git 仓库…',
      busyStatus: '正在流式扫描 Git 项目 .git 缓存…',
      progressLabel: '正在扫描 Git 仓库',
      failLabel: 'Git 扫描失败',
      onSkeleton: (ev) => {
        if (Array.isArray(ev.defaultFolders)) state.clean.git.defaultFolders = ev.defaultFolders;
        if (Array.isArray(ev.customFolders)) state.clean.git.customFolders = ev.customFolders;
        if (Array.isArray(ev.skeletonRepos)) {
          state.clean.git.repos = ev.skeletonRepos;
          state.clean.git.loaded = true;
        }
      },
      onProgress: (ev) => {
        if (!Array.isArray(ev.partialRepos) || !ev.partialRepos.length) return false;
        const byId = new Map(state.clean.git.repos.map((r) => [r.id, r]));
        let changed = false;
        for (const pr of ev.partialRepos) {
          byId.set(pr.id, pr);
          changed = true;
        }
        if (changed) {
          state.clean.git.repos = Array.from(byId.values());
        }
        return changed;
      },
      onComplete: (data) => {
        state.clean.git.repos = (data && data.repos) || [];
        state.clean.git.defaultFolders = (data && data.defaultFolders) || [];
        state.clean.git.customFolders = (data && data.customFolders) || [];
        state.clean.git.totalGitSize = (data && data.totalGitSize) || 0;
        state.clean.git.scanDurationMs = (data && data.scanDurationMs) || 0;
        state.clean.git.loaded = true;
        const validIds = new Set(state.clean.git.repos.map((r) => r.id));
        for (const sid of Array.from(state.clean.git.selected)) {
          if (!validIds.has(sid)) state.clean.git.selected.delete(sid);
        }
        renderCleanView();
        setStatus(`Git 扫描完成 · 共 ${state.clean.git.repos.length} 个项目，总计 ${fmtBytes(state.clean.git.totalGitSize)} (${state.clean.git.scanDurationMs}ms)`, 'ok');
      }
    });
  }

  function buildGitRepoRowHtml(r) {
    const checked = state.clean.git.selected.has(r.id);
    const isPending = r.gitSize < 0;
    const ts = r.lastCommitAt || r.modifiedAt || null;
    const detailParts = [r.path.replace(/^\/Users\/[^/]+/, '~')];
    if (r.branch) detailParts.push(`分支 ${r.branch}`);
    if (r.lfsSize > 0) detailParts.push(`含 LFS ${fmtBytes(r.lfsSize)}`);
    const safetyBadge = isPending
      ? '<span class="badge gray">扫描中…</span>'
      : (r.hasUncommitted
        ? '<span class="badge orange" title="存在未提交改动；git gc 不会影响工作区改动，但移除 .git 前请注意">有未提交改动</span>'
        : '<span class="badge green" title="可通过 git gc 安全压缩过期对象与 reflog">安全瘦身</span>');
    return `
      <div class="clean-row-wrap" data-git-wrap="${esc(r.id)}">
        <div class="clean-row" data-git-id="${esc(r.id)}">
          <div class="clean-col-check">
            <div class="checkbox${checked ? ' checked' : ''}" data-git-check="${esc(r.id)}"></div>
          </div>
          <div class="apps-name-wrap">
            <div class="clean-name-line">
              <div class="apps-name" title="${esc(r.name)}">${esc(r.name)}</div>
              ${r.branch ? `<span class="clean-count-pill">${esc(r.branch)}</span>` : ''}
            </div>
            <div class="apps-meta" title="${esc(detailParts.join(' · '))}">${esc(detailParts.join(' · '))}</div>
          </div>
          <div><span class="badge gray">Git 仓库</span></div>
          <div class="clean-size">${isPending ? '计算中…' : fmtBytes(r.gitSize)}</div>
          <div class="clean-date">${fmtDate(ts)}</div>
          <div>${safetyBadge}</div>
          <div class="clean-ops">
            <button class="pip-op-btn" data-clean-reveal="${esc(r.gitDirPath)}" title="在访达中显示 .git">定位</button>
          </div>
        </div>
      </div>`;
  }

  function resolveCleanRenderSpec() {
    if (state.clean.cat === 'git') {
      return {
        rows: gitFilteredRepos(),
        emptyHtml: state.clean.git.loaded
          ? '当前时间范围或搜索条件下没有匹配的 Git 项目，可点击上方「+ 添加项目目录」扩展扫描路径'
          : '正在扫描 Git 项目…',
        getKey: (r) => r.id,
        getSig: (r) => `${r.gitSize}|${r.branch || ''}|${r.lastCommitAt || r.modifiedAt || 0}|${r.hasUncommitted ? 1 : 0}|${state.clean.git.selected.has(r.id) ? 1 : 0}|${state.clean.sort.key}:${state.clean.sort.dir}`,
        buildRowHtml: buildGitRepoRowHtml,
      };
    }

    const filtered = cleanFilteredItems();
    const entries = buildCleanDisplayEntries(filtered);
    const hasQuery = Boolean((state.query || '').trim());
    return {
      rows: entries,
      emptyHtml: '当前分类下没有可清理的缓存文件',
      getKey: (e) => e.key,
      getSig: (e) => {
        if (e.kind === 'app') {
          const exp = (hasQuery || state.clean.appExpanded.has(e.appId)) ? 1 : 0;
          const itemSigs = e.items.map((it) => {
            const kExp = state.clean.expanded.has(it.id) ? 1 : 0;
            const kids = state.clean.children[it.id];
            const selKids = state.clean.childSelected[it.id];
            const kSig = kids ? `${kids.length}:${selKids ? selKids.size : 0}` : '';
            return `${it.id}:${cleanParentCheckState(it)}:${kExp}:${kSig}`;
          }).join(',');
          return `app|${exp}|${e.size}|${state.clean.sort.key}:${state.clean.sort.dir}|${itemSigs}`;
        }
        const it = e.item;
        const exp = state.clean.expanded.has(it.id) ? 1 : 0;
        const kids = state.clean.children[it.id];
        const selKids = state.clean.childSelected[it.id];
        const kSig = kids ? `${kids.length}:${selKids ? selKids.size : 0}` : '';
        return `${it.size}|${it.safety}|${cleanParentCheckState(it)}|${exp}|${kSig}|${state.clean.sort.key}:${state.clean.sort.dir}`;
      },
      buildRowHtml: (e) => {
        if (e.kind === 'app') {
          const isExpanded = hasQuery || state.clean.appExpanded.has(e.appId);
          return buildCleanAppGroupHtml(e, isExpanded);
        }
        return buildCleanItemRowHtml(e.item);
      },
    };
  }

  // 顶层统一渲染出口：所有清理分类（含 Git 仓库与普通应用缓存）共用同一套 DOM diff 与选择状态更新
  function renderCleanView(opts = {}) {
    const dlBar = $('#clean-dl-bar');
    if (dlBar) dlBar.hidden = state.clean.cat !== 'downloads';
    const gitBar = $('#clean-git-bar');
    if (gitBar) gitBar.hidden = state.clean.cat !== 'git';
    renderGitFoldersBar();

    const body = $('#clean-table-body');
    const spec = resolveCleanRenderSpec();
    patchKeyedRows(body, spec.rows, {
      animateRemove: !!opts.animateRemove,
      emptyHtml: spec.emptyHtml,
      getKey: spec.getKey,
      getSig: spec.getSig,
      buildRowHtml: spec.buildRowHtml,
    });
    updateCleanSelectionUI();
  }

  function collectCleanTargets(sourceItems = state.clean.items) {
    const targets = [];
    for (const it of sourceItems) {
      const pState = cleanParentCheckState(it);
      if (pState === 'none') continue;
      if (pState === 'indeterminate') {
        const kids = state.clean.children[it.id] || [];
        const selKids = state.clean.childSelected[it.id] || new Set();
        const picked = kids.filter((c) => selKids.has(c.id));
        if (picked.length) {
          targets.push({
            id: it.id,
            category: it.category,
            childPaths: picked.map((c) => c.path),
            label: `${it.name}（已选 ${picked.length} 项）`,
            detail: picked.map((c) => c.name).slice(0, 4).join('、') + (picked.length > 4 ? ' 等' : ''),
            size: picked.reduce((a, c) => a + Math.max(0, c.size || 0), 0),
          });
        }
      } else {
        targets.push({
          id: it.id,
          category: it.category,
          childPaths: null,
          label: it.name,
          detail: it.path ? it.path.replace(/^\/Users\/[^/]+/, '~') : it.detail,
          size: Math.max(0, it.size || 0),
        });
      }
    }
    return targets;
  }

  function executeCleanForApp(appId) {
    const appItems = state.clean.items.filter((it) => cleanGroupKey(it) === appId);
    if (!appItems.length) return;
    let chosen = collectCleanTargets(appItems);
    if (!chosen.length) {
      if (appId === 'group:sys-logs') {
        state.clean.appExpanded.add(appId);
        renderCleanView();
        toast('请先展开并勾选需要清理的应用日志');
        return;
      }
      const safeItems = appItems.filter((it) => it.safety === 'safe');
      const fallback = safeItems.length ? safeItems : appItems;
      for (const it of fallback) {
        state.clean.selected.add(it.id);
        if (state.clean.children[it.id]) {
          state.clean.childSelected[it.id] = new Set(state.clean.children[it.id].map((c) => c.id));
        }
      }
      renderCleanView();
      chosen = collectCleanTargets(appItems);
    }
    const appName = appItems[0].appName || appId;
    executeCleanView(chosen, appId === 'group:sys-logs' ? `清理应用日志：${appName}` : `清理应用缓存：${appName}`);
  }

  function updateCleanSelectionUI() {
    if (state.clean.cat === 'git') {
      const picked = (state.clean.git.repos || []).filter((r) => state.clean.git.selected.has(r.id));
      const count = picked.length;
      const bytes = picked.reduce((a, r) => a + Math.max(0, r.gitSize || 0), 0);
      const runBtn = $('#clean-run');
      if (runBtn) {
        runBtn.disabled = count === 0;
        runBtn.textContent = count > 0 ? `清理 Git (${count} · ${fmtBytes(bytes)})` : '清理选中';
      }
      const sub = $('#clean-sub');
      if (sub) {
        sub.textContent = `已扫描 ${state.clean.git.repos.length} 个 Git 仓库 · .git 合计占用 ${fmtBytes(state.clean.git.totalGitSize)} · 支持按时间范围瘦身或隔离`;
      }
      return;
    }

    let count = 0;
    let bytes = 0;
    for (const it of state.clean.items) {
      const pState = cleanParentCheckState(it);
      if (pState === 'none') continue;
      count += 1;
      bytes += cleanItemSelectedBytes(it);
    }
    const runBtn = $('#clean-run');
    if (runBtn) {
      runBtn.disabled = count === 0;
      runBtn.textContent = count > 0 ? `清理选中 (${count} · ${fmtBytes(bytes)})` : '清理选中';
    }
    const sub = $('#clean-sub');
    if (sub && state.clean.loaded) {
      const skipNote = state.clean.brewSkipped.length
        ? ` · 已保护基础组件 ${state.clean.brewSkipped.slice(0, 4).join('、')}`
        : '';
      sub.textContent = `共发现 ${state.clean.items.length} 项 · 已选 ${count} 项（预计释放 ${fmtBytes(bytes)}，点右侧 ▸ 可展开勾选具体文件）${skipNote}`;
    }
  }

  async function executeGitCleanModal() {
    if (state.busy) return;
    const picked = (state.clean.git.repos || []).filter((r) => state.clean.git.selected.has(r.id));
    if (!picked.length) return;
    const totalBytes = picked.reduce((a, r) => a + Math.max(0, r.gitSize || 0), 0);
    let timeRange = state.clean.git.range || '30d';
    let cleanMode = 'gc';

    showModal({
      title: '清理 Git 项目缓存',
      sub: `已选 ${picked.length} 个仓库 · 当前 .git 总占用 ${fmtBytes(totalBytes)}`,
      wide: true,
      body: `
        <div class="impact-row" style="margin-bottom:8px">
          <span class="label">时间范围</span>
          <select id="git-clean-range-select" class="git-range-select">
            <option value="all" ${timeRange === 'all' ? 'selected' : ''}>全部过期缓存与不可达对象 (now)</option>
            <option value="7d" ${timeRange === '7d' ? 'selected' : ''}>7 天前过期对象与 reflog</option>
            <option value="30d" ${timeRange === '30d' ? 'selected' : ''}>30 天前过期对象与 reflog</option>
            <option value="90d" ${timeRange === '90d' ? 'selected' : ''}>90 天前过期对象与 reflog</option>
            <option value="365d" ${timeRange === '365d' ? 'selected' : ''}>1 年前过期对象与 reflog</option>
          </select>
        </div>
        <div class="clean-mode-row" id="git-clean-mode-row">
          <label class="clean-mode-opt active" data-git-mode="gc">
            <div class="clean-mode-title">安全瘦身（git gc · 推荐）</div>
            <div class="clean-mode-desc">按所选时间范围清理过期 reflog、松散不可达对象与本地 LFS 缓存并压缩包文件，保留代码与完整提交历史。</div>
          </label>
          <label class="clean-mode-opt" data-git-mode="remove-git">
            <div class="clean-mode-title">移除 .git 历史（进隔离区）</div>
            <div class="clean-mode-desc">将整个 .git 目录移入安全隔离区以彻底释放空间（保留代码文件，且可在恢复中心一键还原 .git）。</div>
          </label>
        </div>
        <div class="apps-checklist" style="margin-top:10px;max-height:190px">
          ${picked.map((r) => `
            <div class="apps-check-item" style="cursor:default">
              <div class="apps-item-main">
                <div class="apps-item-top">
                  <span class="apps-item-label">${esc(r.name)}</span>
                  <span class="apps-item-size">${fmtBytes(r.gitSize)}</span>
                </div>
                <div class="apps-item-path mono">${esc(r.path.replace(/^\/Users\/[^/]+/, '~'))}</div>
              </div>
            </div>
          `).join('')}
        </div>
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn danger" id="modal-confirm">开始清理</button>`,
    });

    $('#git-clean-range-select').addEventListener('change', (e) => { timeRange = e.target.value; });
    $$('#git-clean-mode-row .clean-mode-opt').forEach((opt) => {
      opt.addEventListener('click', () => {
        cleanMode = opt.dataset.gitMode;
        $$('#git-clean-mode-row .clean-mode-opt').forEach((x) => x.classList.toggle('active', x === opt));
      });
    });
    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-confirm').addEventListener('click', async () => {
      state.busy = true;
      closeModal();
      showModal({
        title: '正在清理 Git 缓存',
        sub: `共 ${picked.length} 个项目`,
        body: '<div class="log-view" id="log-view"></div>',
        actions: '<button class="btn ghost" id="modal-close-log" disabled>执行中…</button>',
        dismissible: false,
      });
      const logView = $('#log-view');
      const append = (text, cls) => {
        const line = document.createElement('div');
        line.className = 'log-line' + (cls ? ` ${cls}` : '');
        line.textContent = text;
        logView.appendChild(line);
        logView.scrollTop = logView.scrollHeight;
      };
      const finishBtn = $('#modal-close-log');
      try {
        const res = await call('gitClean', {
          repoPaths: picked.map((r) => r.path),
          timeRange,
          cleanMode,
        }, (payload) => {
          if (payload && payload.line) append(payload.line);
        });
        append(`✓ 完成，共释放 ${fmtBytes((res && res.freedBytes) || 0)}`, 'ok');
        finishBtn.disabled = false;
        finishBtn.textContent = '完成';
        finishBtn.addEventListener('click', closeModal);
        setTimeout(async () => {
          closeModal();
          await loadGitScan({ force: true });
        }, 350);
      } catch (err) {
        append(`✗ ${err.message}`, 'err');
        finishBtn.disabled = false;
        finishBtn.textContent = '关闭';
        finishBtn.addEventListener('click', closeModal);
      } finally {
        state.busy = false;
      }
    });
  }

  async function executeCleanView(chosenOverride = null, modalTitle = '确认清理选中项') {
    if (state.busy) return;
    const chosen = Array.isArray(chosenOverride) ? chosenOverride : collectCleanTargets();
    if (!chosen.length) return;
    const totalBytes = chosen.reduce((acc, it) => acc + Math.max(0, it.size || 0), 0);
    const chosenIds = new Set(chosen.map((c) => c.id));
    let runningApps = [];
    try {
      const pre = await call('cleanPrecheckRunning', { ids: Array.from(chosenIds) });
      runningApps = (pre && pre.runningApps) || [];
    } catch (_) {
      runningApps = [];
    }
    const quittableApps = runningApps.filter((a) => a.canGracefullyQuit);
    let mode = state.clean.storageMode || 'quarantine';
    let runningPolicy = 'skip';

    showModal({
      title: modalTitle,
      sub: `共 ${chosen.length} 项，预计处理 ${fmtBytes(totalBytes)}`,
      body: `
        <div class="notice info">默认先移入同卷 APFS 隔离区（不占额外空间、免系统权限支持应用内一键无损撤销）；确认无异常后可在「清理历史与急救」中彻底清空释放空间。</div>
        ${runningApps.length ? `
          <div class="notice warn" style="margin-top:8px">
            <div>检测到 ${runningApps.length} 个应用正在运行（${esc(runningApps.map((a) => a.appName).join('、'))}）：</div>
            ${quittableApps.length ? `
              <div style="display:flex;gap:12px;margin-top:6px;font-size:11.5px">
                <label style="display:flex;align-items:center;gap:4px;cursor:pointer">
                  <input type="radio" name="clean-running-policy" value="skip" checked> <span>跳过运行中的应用</span>
                </label>
                <label style="display:flex;align-items:center;gap:4px;cursor:pointer">
                  <input type="radio" name="clean-running-policy" value="quitAndClean"> <span>安全退出应用</span>
                </label>
              </div>
            ` : ''}
          </div>
        ` : ''}
        <div class="clean-mode-row" id="clean-mode-row">
          <label class="clean-mode-opt${mode === 'quarantine' ? ' active' : ''}" data-mode="quarantine">
            <input type="radio" name="clean-mode" value="quarantine" ${mode === 'quarantine' ? 'checked' : ''}>
            <div>
              <div style="font-weight:600">应用隔离区（推荐）</div>
              <div class="apps-meta">同卷原子移动，支持一键撤销与安全合并</div>
            </div>
          </label>
          <label class="clean-mode-opt${mode === 'trash' ? ' active' : ''}" data-mode="trash">
            <input type="radio" name="clean-mode" value="trash" ${mode === 'trash' ? 'checked' : ''}>
            <div>
              <div style="font-weight:600">移入废纸篓</div>
              <div class="apps-meta">进入废纸篓，受 TCC 保护需在访达放回</div>
            </div>
          </label>
        </div>
        <div class="apps-checklist" style="margin-top:10px;max-height:190px">
          ${chosen.map((it) => `
            <div class="apps-check-item" style="cursor:default">
              <div class="apps-item-main">
                <div class="apps-item-top">
                  <span class="apps-item-label">${esc(it.label)}</span>
                  <span class="apps-item-size">${fmtBytes(it.size)}</span>
                </div>
                <div class="apps-item-path mono">${esc(it.detail)}</div>
              </div>
            </div>
          `).join('')}
        </div>
      `,
      actions: `
        <button class="btn ghost" id="modal-cancel">取消</button>
        <button class="btn danger" id="modal-confirm">开始清理</button>`,
    });
    $$('input[name="clean-running-policy"]').forEach((r) => {
      r.addEventListener('change', () => { runningPolicy = r.value; });
    });
    $$('#clean-mode-row .clean-mode-opt').forEach((opt) => {
      opt.addEventListener('click', () => {
        mode = opt.dataset.mode;
        state.clean.storageMode = mode;
        $$('#clean-mode-row .clean-mode-opt').forEach((x) => x.classList.toggle('active', x === opt));
      });
    });
    $('#modal-cancel').addEventListener('click', closeModal);
    $('#modal-confirm').addEventListener('click', async () => {
      state.busy = true;
      closeModal();
      showModal({
        title: '正在清理',
        sub: `共 ${chosen.length} 项`,
        body: '<div class="log-view" id="log-view"></div>',
        actions: '<button class="btn ghost" id="modal-close-log" disabled>执行中…</button>',
        dismissible: false,
      });
      const logView = $('#log-view');
      const append = (text, cls) => {
        const line = document.createElement('div');
        line.className = 'log-line' + (cls ? ` ${cls}` : '');
        line.textContent = text;
        logView.appendChild(line);
        logView.scrollTop = logView.scrollHeight;
      };
      const finishBtn = $('#modal-close-log');

      try {
        const payloadItems = chosen.map((t) => (
          t.childPaths ? { id: t.id, childPaths: t.childPaths } : { id: t.id }
        ));
        const res = await call('cleanExecute', { items: payloadItems, storageMode: mode, runningPolicy }, (payload) => {
          if (payload && payload.line) append(payload.line, payload.line.startsWith('$ ') ? 'cmd' : '');
        });
        const hasBrewCli = chosen.some((it) => it.cleanKind === 'brew-cleanup' || it.cleanKind === 'brew-cleanup-all' || it.cleanKind === 'brew-autoremove');
        if (res && res.code === 0) {
          append('✓ 清理完成', 'ok');
          setStatus('垃圾清理完成', 'ok');
          finishBtn.disabled = false;
          finishBtn.textContent = '完成';
          finishBtn.addEventListener('click', closeModal);
          setTimeout(async () => {
            closeModal();
            if (hasBrewCli) {
              await loadCleanScan({ animateRemove: true });
              try { await scan({ animateRemove: true }); } catch (_) {}
            } else {
              await refreshCleanedItemsPartially(chosen.map((it) => it.id));
            }
          }, 220);
        } else {
          append('✗ 部分项目清理失败，请查看上方日志', 'err');
          setStatus('部分清理失败', 'error');
          finishBtn.disabled = false;
          finishBtn.textContent = '关闭';
          finishBtn.addEventListener('click', closeModal);
        }
      } catch (err) {
        append(`✗ ${err.message}`, 'err');
        setStatus('清理失败', 'error');
        finishBtn.disabled = false;
        finishBtn.textContent = '关闭';
        finishBtn.addEventListener('click', closeModal);
      } finally {
        state.busy = false;
      }
    });
  }

  async function openCleanRecoveryModal() {
    showModal({
      title: '清理历史与急救恢复中心',
      sub: '同卷 APFS 隔离区支持免权限一键撤销；若目录缺失报错可一键重建骨架',
      body: '<div class="loading-block"><div class="spinner"></div><div>正在读取清理事务清单…</div></div>',
      actions: '<button class="btn ghost" id="modal-close-rec">关闭</button>',
    });
    $('#modal-close-rec').addEventListener('click', closeModal);

    let overview;
    try {
      overview = await call('cleanHistoryList');
    } catch (err) {
      toast(`读取清理历史失败：${err.message}`);
      closeModal();
      return;
    }

    const batches = (overview && overview.batches) || [];
    const qBytes = (overview && overview.totalSize) || 0;
    const expiredCount = (overview && overview.expiredBatchCount) || 0;

    const bodyHtml = `
      <div class="recovery-summary">
        <div>
          <div style="font-weight:600;font-size:12.5px">隔离区当前暂存：${fmtBytes(qBytes)}</div>
          <div class="apps-meta">${expiredCount > 0 ? `其中 ${expiredCount} 个批次已超过 7 天，可随时彻底释放磁盘空间` : '彻底释放后仍保留目录骨架急救清单'}</div>
        </div>
        <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap">
          <select id="rec-conflict-policy" class="pip-op-btn" title="原路径已有新文件时的还原冲突策略" style="padding:4px 8px">
            <option value="safeMerge" selected>冲突策略：安全合并补缺</option>
            <option value="backupAndOverwrite">冲突策略：备份现存(.bak)并覆盖</option>
            <option value="skipExisting">冲突策略：跳过已存在</option>
          </select>
          <button class="btn ghost" id="rec-purge-expired" ${expiredCount > 0 ? '' : 'disabled'}>清理过期批次 (${expiredCount})</button>
          <button class="btn danger" id="rec-purge-all" ${qBytes > 0 ? '' : 'disabled'}>清空隔离区释放空间</button>
        </div>
      </div>
      <div id="rec-batches-wrap" style="max-height:360px;overflow-y:auto">
        ${batches.length ? batches.map((b) => {
          const ts = b.createdAt ? fmtDate(b.createdAt) : b.batchId;
          const hasRestorable = (b.items || []).some((it) => it.storageMode !== 'cli' && it.status === 'active');
          const hasQuarantine = b.storageMode === 'quarantine' && b.status !== 'purged' && b.status !== 'restored';
          const brewCmd = (b.brewRemovedFormulae && b.brewRemovedFormulae.length)
            ? `brew install ${b.brewRemovedFormulae.map((x) => x.name).join(' ')}`
            : '';
          return `
            <div class="recovery-batch">
              <div class="recovery-batch-head">
                <div>
                  <div style="font-weight:600;font-size:12px">批次 ${esc(b.batchId)} · ${esc(ts)}</div>
                  <div class="apps-meta">${b.storageMode === 'trash' ? '废纸篓模式' : '隔离区模式'} · ${esc(b.summary || `${(b.items || []).length} 项`)} · ${fmtBytes(b.totalSize || 0)}</div>
                </div>
                <div class="recovery-batch-ops">
                  ${hasRestorable ? `<button class="pip-op-btn" data-rec-restore-batch="${esc(b.batchId)}">一键撤销</button>` : ''}
                  ${brewCmd ? `<button class="pip-op-btn" data-rec-copy-cmd="${esc(brewCmd)}">复制 Brew 重装命令</button>` : ''}
                  <button class="pip-op-btn" data-rec-repair-batch="${esc(b.batchId)}" title="按记录重建缺失目录骨架与权限">急救重建目录</button>
                  ${hasQuarantine ? `<button class="pip-op-btn danger" data-rec-purge-batch="${esc(b.batchId)}">彻底释放</button>` : ''}
                </div>
              </div>
              <div class="recovery-items">
                ${(() => {
                  const renderSingleItem = (it) => `
                    <div class="recovery-item">
                      <div style="min-width:0;flex:1">
                        <div style="font-weight:500;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(it.originalPath)}">${esc((it.appName ? `${it.appName} · ` : '') + (it.originalPath.split('/').pop() || it.itemId))}</div>
                        <div class="apps-meta mono" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(it.originalPath.replace(/^\/Users\/[^/]+/, '~'))}</div>
                      </div>
                      <div style="display:flex;align-items:center;gap:6px;flex-shrink:0">
                        <span class="apps-item-size">${fmtBytes(it.size || 0)}</span>
                        ${it.status === 'restored' ? '<span class="badge green">已撤销</span>' : (it.status === 'purged' ? '<span class="badge gray">已释放</span>' : (it.storageMode !== 'cli' ? `<button class="pip-op-btn" data-rec-restore-item="${esc(it.entryId)}" data-rec-batch="${esc(b.batchId)}">撤销</button>` : '<span class="badge gray">CLI</span>'))}
                      </div>
                    </div>`;

                  const groups = [];
                  const groupByKey = new Map();
                  for (const it of (b.items || [])) {
                    const isApp = it.category === 'desktop-app' || Boolean(it.appId) || Boolean(it.appName);
                    const gKey = isApp ? `app:${it.appId || it.appName}` : 'misc';
                    if (!groupByKey.has(gKey)) {
                      const g = { key: gKey, isApp, appName: it.appName || it.appId || '其他项目', appId: it.appId || '', items: [] };
                      groupByKey.set(gKey, g);
                      groups.push(g);
                    }
                    groupByKey.get(gKey).items.push(it);
                  }

                  return groups.map((g) => {
                    if (!g.isApp) {
                      return g.items.map(renderSingleItem).join('');
                    }
                    const totalGroupSize = g.items.reduce((sum, x) => sum + (x.size || 0), 0);
                    const activeEntries = g.items.filter((x) => x.storageMode !== 'cli' && x.status === 'active');
                    const entryIds = activeEntries.map((x) => x.entryId);
                    const hasBundle = g.items.some((x) => (x.originalPath || '').endsWith('.app') || x.category === 'desktop-app');
                    const allRestored = g.items.length > 0 && g.items.every((x) => x.status === 'restored');
                    const collapsedByDefault = g.items.length > 3;
                    return `
                      <div class="recovery-app-group">
                        <div class="recovery-app-head">
                          <div style="min-width:0;flex:1">
                            <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
                              <span class="badge ${hasBundle ? 'blue' : 'gray'}">${hasBundle ? '应用卸载' : '应用关联'}</span>
                              <span style="font-weight:600;font-size:12px">${esc(g.appName)}</span>
                              <span class="apps-meta">共 ${g.items.length} 项 · ${fmtBytes(totalGroupSize)}</span>
                            </div>
                            ${g.appId ? `<div class="apps-meta mono">${esc(g.appId)}</div>` : ''}
                          </div>
                          <div style="display:flex;align-items:center;gap:6px;flex-shrink:0">
                            ${entryIds.length ? `<button class="pip-op-btn primary" data-rec-restore-app="${esc(b.batchId)}" data-rec-entry-ids="${esc(entryIds.join(','))}">还原整个应用 (${entryIds.length})</button>` : (allRestored ? '<span class="badge green">整应用已还原</span>' : '')}
                            <button class="pip-op-btn" data-rec-toggle-app>${collapsedByDefault ? `展开明细 (${g.items.length}) ▾` : '收起 ▴'}</button>
                          </div>
                        </div>
                        <div class="recovery-app-items" ${collapsedByDefault ? 'hidden' : ''}>
                          ${g.items.map(renderSingleItem).join('')}
                        </div>
                      </div>`;
                  }).join('');
                })()}
              </div>
            </div>
          `;
        }).join('') : '<div class="apps-meta" style="padding:24px;text-align:center">暂无清理历史记录</div>'}
      </div>
    `;

    showModal({
      title: '清理历史与急救恢复中心',
      sub: `共 ${batches.length} 个历史批次`,
      body: bodyHtml,
      actions: '<button class="btn ghost" id="modal-close-rec">关闭</button>',
    });
    $('#modal-close-rec').addEventListener('click', closeModal);

    const purgeExpiredBtn = $('#rec-purge-expired');
    if (purgeExpiredBtn) {
      purgeExpiredBtn.addEventListener('click', async () => {
        const r = await call('cleanPurgeQuarantine', { mode: 'expired' });
        toast(`已清理过期批次并释放 ${fmtBytes((r && r.reclaimedBytes) || 0)}`);
        openCleanRecoveryModal();
      });
    }

    const purgeAllBtn = $('#rec-purge-all');
    if (purgeAllBtn) {
      purgeAllBtn.addEventListener('click', async () => {
        const r = await call('cleanPurgeQuarantine', { mode: 'all' });
        toast(`已彻底释放 ${fmtBytes((r && r.reclaimedBytes) || 0)}`);
        openCleanRecoveryModal();
      });
    }

    const batchesWrap = $('#rec-batches-wrap');
    if (batchesWrap) {
      batchesWrap.addEventListener('click', async (e) => {
        const copyBtn = e.target.closest('[data-rec-copy-cmd]');
        if (copyBtn) {
          await call('copy', { text: copyBtn.dataset.recCopyCmd });
          toast('已复制重装命令到剪贴板');
          return;
        }
        const toggleAppBtn = e.target.closest('[data-rec-toggle-app]');
        if (toggleAppBtn) {
          const groupEl = toggleAppBtn.closest('.recovery-app-group');
          const listEl = groupEl && groupEl.querySelector('.recovery-app-items');
          if (listEl) {
            const nextHidden = !listEl.hidden;
            listEl.hidden = nextHidden;
            const count = listEl.querySelectorAll('.recovery-item').length;
            toggleAppBtn.textContent = nextHidden ? `展开明细 (${count}) ▾` : '收起 ▴';
          }
          return;
        }
        const ra = e.target.closest('[data-rec-restore-app]');
        if (ra) {
          const policy = ($('#rec-conflict-policy') && $('#rec-conflict-policy').value) || 'safeMerge';
          const entryIds = (ra.dataset.recEntryIds || '').split(',').filter(Boolean);
          const r = await call('cleanRestoreBatch', { batchId: ra.dataset.recRestoreApp, entryIds, conflictPolicy: policy });
          toast((r && r.messages && r.messages[0]) || `已还原应用（${(r && r.restoredCount) || 0} 项）`);
          openCleanRecoveryModal();
          if (state.view === 'apps' || state.apps.loaded) loadDesktopApps({ animateRemove: false });
          if (state.clean.loaded) loadCleanScan();
          return;
        }
        const rb = e.target.closest('[data-rec-restore-batch]');
        if (rb) {
          const policy = ($('#rec-conflict-policy') && $('#rec-conflict-policy').value) || 'safeMerge';
          const r = await call('cleanRestoreBatch', { batchId: rb.dataset.recRestoreBatch, conflictPolicy: policy });
          toast((r && r.messages && r.messages[0]) || '已执行还原');
          openCleanRecoveryModal();
          if (state.view === 'apps' || state.apps.loaded) loadDesktopApps({ animateRemove: false });
          if (state.clean.loaded) loadCleanScan();
          return;
        }
        const ri = e.target.closest('[data-rec-restore-item]');
        if (ri) {
          const policy = ($('#rec-conflict-policy') && $('#rec-conflict-policy').value) || 'safeMerge';
          const r = await call('cleanRestoreBatch', { batchId: ri.dataset.recBatch, entryIds: [ri.dataset.recRestoreItem], conflictPolicy: policy });
          toast((r && r.messages && r.messages[0]) || '已执行还原');
          openCleanRecoveryModal();
          if (state.view === 'apps' || state.apps.loaded) loadDesktopApps({ animateRemove: false });
          if (state.clean.loaded) loadCleanScan();
          return;
        }
        const rep = e.target.closest('[data-rec-repair-batch]');
        if (rep) {
          const r = await call('cleanFirstAidRepair', { batchId: rep.dataset.recRepairBatch });
          if (r && r.suggestedFixCommand) {
            await call('copy', { text: r.suggestedFixCommand });
            toast(`${(r.messages && r.messages[0]) || '检测到权限异常'}（已复制修复命令到剪贴板）`);
          } else {
            toast((r && r.messages && r.messages[0]) || '目录骨架检查完成');
          }
          return;
        }
        const pb = e.target.closest('[data-rec-purge-batch]');
        if (pb) {
          const r = await call('cleanPurgeQuarantine', { mode: 'selected', batchIds: [pb.dataset.recPurgeBatch] });
          toast(`已彻底释放 ${fmtBytes((r && r.reclaimedBytes) || 0)}`);
          openCleanRecoveryModal();
        }
      });
    }
  }

  /* ---------------- 事件 ---------------- */

  function bindEvents() {
    $('#search').addEventListener('input', (e) => {
      state.query = e.target.value;
      $('#search-clear').hidden = !state.query;
      if (state.view === 'cluster') renderClusters();
      else if (state.view === 'apps') renderDesktopApps();
      else if (state.view === 'clean') renderCleanView();
      else if (state.view === 'docker') renderDockerView();
      else if (state.view === 'memory') renderMemoryTable();
      else renderTable();
    });

    $('#search-clear').addEventListener('click', () => {
      state.query = '';
      $('#search').value = '';
      $('#search-clear').hidden = true;
      if (state.view === 'cluster') renderClusters();
      else if (state.view === 'apps') renderDesktopApps();
      else if (state.view === 'clean') renderCleanView();
      else if (state.view === 'docker') renderDockerView();
      else if (state.view === 'memory') renderMemoryTable();
      else renderTable();
    });

    bindMemoryEvents();

    $('#list-filters').addEventListener('click', (e) => {
      const btn = e.target.closest('.list-filter-pill');
      if (!btn) return;
      setFilter(btn.dataset.filter);
    });

    $('#view-switch').addEventListener('click', (e) => {
      const btn = e.target.closest('button');
      if (!btn) return;
      switchView(btn.dataset.view);
    });

    $('#btn-refresh').addEventListener('click', async () => {
      if (state.busy) return;
      try {
        await refreshActiveView();
      } catch (e) { toast(e.message); }
    });

    bindTableSort('#table-head', () => state.sort, (s) => { state.sort = s; }, () => renderTable());
    bindTableSort('#apps-table-head', () => state.apps.sort, (s) => { state.apps.sort = s; }, () => renderDesktopApps());
    bindTableSort('#pip-table-head', () => state.pip.sort, (s) => { state.pip.sort = s; }, () => renderPipTable());
    bindTableSort('#npm-npx-head', () => state.npm.npxSort, (s) => { state.npm.npxSort = s; }, () => renderNpmOverview());
    bindTableSort('#npm-data-head', () => state.npm.dataSort, (s) => { state.npm.dataSort = s; }, () => renderNpmData());
    bindTableSort('#clean-table-head', () => state.clean.sort, (s) => { state.clean.sort = s; }, () => renderCleanView());
    bindTableSort('#docker-images-head', () => state.docker.imgSort, (s) => { state.docker.imgSort = s; }, () => renderDockerView());
    bindTableSort('#docker-containers-head', () => state.docker.ctrSort, (s) => { state.docker.ctrSort = s; }, () => renderDockerView());
    bindTableSort('#docker-volumes-head', () => state.docker.volSort, (s) => { state.docker.volSort = s; }, () => renderDockerView());
    bindTableSort('#mem-table-head', () => state.memory.sort, (s) => { state.memory.sort = s; }, () => renderMemoryTable());

    $('#table-body').addEventListener('click', (e) => {
      const check = e.target.closest('.checkbox');
      if (check) {
        e.stopPropagation();
        const id = check.dataset.check;
        if (state.selected.has(id)) state.selected.delete(id);
        else state.selected.add(id);
        check.classList.toggle('checked', state.selected.has(id));
        const row = check.closest('.pkg-row');
        if (row) row.classList.toggle('checked-row', state.selected.has(id));
        updateSelectionStatus();
        return;
      }
      const row = e.target.closest('.pkg-row');
      if (!row) return;
      const pkg = state.packages.find((p) => p.id === row.dataset.id);
      if (pkg) openDetail(pkg);
    });

    $('#cluster-grid').addEventListener('click', (e) => {
      const card = e.target.closest('.cluster-card');
      if (!card) return;
      const pkg = state.packages.find((p) => p.name === card.dataset.root);
      if (pkg) openDetail(pkg);
    });

    $('#drawer-close').addEventListener('click', closeDrawer);

    $('#drawer').addEventListener('click', (e) => {
      const reveal = e.target.closest('[data-reveal]');
      if (reveal) {
        call('reveal', { path: reveal.dataset.reveal });
        return;
      }
      const copy = e.target.closest('[data-copy]');
      if (copy) {
        call('copy', { text: copy.dataset.copy });
        toast('已复制路径');
      }
    });

    $('#clean-history-btn').addEventListener('click', openCleanRecoveryModal);
    $('#clean-brew-modal').addEventListener('click', openCleanup);

    $('#clean-cats').addEventListener('click', (e) => {
      const btn = e.target.closest('button');
      if (!btn) return;
      state.clean.cat = btn.dataset.cleanCat;
      $$('#clean-cats button').forEach((b) => b.classList.toggle('active', b === btn));
      renderCleanView();
      if (state.clean.cat === 'downloads' && !state.clean.downloadsIncluded) {
        loadCleanActiveTab({ includeDownloads: true });
      } else if (state.clean.cat === 'git' && !state.clean.git.loaded) {
        loadCleanActiveTab();
      }
    });
    $('#clean-git-ranges').addEventListener('click', (e) => {
      const btn = e.target.closest('button');
      if (!btn) return;
      state.clean.git.range = btn.dataset.gitRange;
      $$('#clean-git-ranges button').forEach((b) => b.classList.toggle('active', b === btn));
      renderCleanView();
    });
    $('#clean-git-add-folder').addEventListener('click', async () => {
      try {
        const res = await call('gitAddFolder');
        if (res && !res.cancelled) {
          await loadGitScan({ force: true });
        }
      } catch (err) {
        toast(err.message);
      }
    });
    $('#clean-git-rescan').addEventListener('click', () => loadGitScan({ force: true }));
    $('#clean-git-sel-all').addEventListener('click', () => {
      for (const r of gitFilteredRepos()) state.clean.git.selected.add(r.id);
      renderCleanView();
    });
    $('#clean-git-unsel-all').addEventListener('click', () => {
      for (const r of gitFilteredRepos()) state.clean.git.selected.delete(r.id);
      renderCleanView();
    });
    $('#clean-git-folders').addEventListener('click', async (e) => {
      const rm = e.target.closest('[data-git-rm-folder]');
      if (!rm) return;
      try {
        await call('gitRemoveFolder', { path: rm.dataset.gitRmFolder });
        await loadGitScan({ force: true });
      } catch (err) {
        toast(err.message);
      }
    });
    $('#clean-dl-types').addEventListener('click', (e) => {
      const btn = e.target.closest('button');
      if (!btn) return;
      state.clean.dlType = btn.dataset.dlType;
      $$('#clean-dl-types button').forEach((b) => b.classList.toggle('active', b === btn));
      renderCleanView();
    });
    $('#clean-dl-sel-filtered').addEventListener('click', () => {
      for (const it of cleanFilteredItems()) {
        state.clean.selected.add(it.id);
        if (state.clean.children[it.id]) {
          state.clean.childSelected[it.id] = new Set(state.clean.children[it.id].map((c) => c.id));
        }
      }
      renderCleanView();
    });
    $('#clean-dl-unsel-filtered').addEventListener('click', () => {
      for (const it of cleanFilteredItems()) {
        state.clean.selected.delete(it.id);
        if (state.clean.children[it.id]) {
          state.clean.childSelected[it.id] = new Set();
        }
      }
      renderCleanView();
    });
    $('#clean-sel-safe').addEventListener('click', () => {
      state.clean.selected.clear();
      state.clean.childSelected = {};
      const pool = state.clean.cat === 'all' ? state.clean.items : cleanFilteredItems();
      for (const it of pool) {
        const rec = !!it.recommended;
        if (rec) state.clean.selected.add(it.id);
        if (state.clean.children[it.id]) {
          state.clean.childSelected[it.id] = new Set(rec ? state.clean.children[it.id].map((c) => c.id) : []);
        }
      }
      renderCleanView();
    });
    $('#clean-sel-none').addEventListener('click', () => {
      state.clean.selected.clear();
      for (const id of Object.keys(state.clean.children)) {
        state.clean.childSelected[id] = new Set();
      }
      renderCleanView();
    });
    $('#clean-run').addEventListener('click', () => {
      if (state.clean.cat === 'git') executeGitCleanModal();
      else executeCleanView();
    });
    $('#clean-table-body').addEventListener('click', (e) => {
      const gitChk = e.target.closest('[data-git-check]');
      const gitRow = e.target.closest('[data-git-id]');
      if ((gitChk || gitRow) && !e.target.closest('[data-clean-reveal]')) {
        const gid = gitChk ? gitChk.dataset.gitCheck : gitRow.dataset.gitId;
        if (!gid) return;
        if (state.clean.git.selected.has(gid)) state.clean.git.selected.delete(gid);
        else state.clean.git.selected.add(gid);
        renderCleanView();
        return;
      }

      const appRun = e.target.closest('[data-clean-app-run]');
      if (appRun) { executeCleanForApp(appRun.dataset.cleanAppRun); return; }

      const appChk = e.target.closest('[data-clean-app-check]');
      if (appChk) {
        const appId = appChk.dataset.cleanAppCheck;
        const appItems = state.clean.items.filter((x) => cleanGroupKey(x) === appId);
        const nextChecked = cleanAppCheckState(appItems) !== 'checked';
        for (const it of appItems) {
          if (nextChecked) state.clean.selected.add(it.id);
          else state.clean.selected.delete(it.id);
          if (state.clean.children[it.id]) {
            state.clean.childSelected[it.id] = new Set(nextChecked ? state.clean.children[it.id].map((c) => c.id) : []);
          }
        }
        renderCleanView();
        return;
      }

      const appExp = e.target.closest('[data-clean-app-expand]');
      const appRow = e.target.closest('.clean-app-row');
      if (appExp || appRow) {
        const appId = appExp ? appExp.dataset.cleanAppExpand : appRow.dataset.cleanAppRow;
        if (!appId) return;
        if (state.clean.appExpanded.has(appId)) state.clean.appExpanded.delete(appId);
        else state.clean.appExpanded.add(appId);
        renderCleanView();
        return;
      }

      const rev = e.target.closest('[data-clean-reveal]');
      if (rev) { call('reveal', { path: rev.dataset.cleanReveal }); return; }

      const exp = e.target.closest('[data-clean-expand]');
      if (exp) { toggleCleanExpand(exp.dataset.cleanExpand); return; }

      const childRow = e.target.closest('.clean-child-row');
      if (childRow) {
        const parentId = childRow.dataset.cleanParent;
        const childId = childRow.dataset.cleanChild;
        if (!parentId || !childId) return;
        const set = state.clean.childSelected[parentId] || (state.clean.childSelected[parentId] = new Set());
        if (set.has(childId)) set.delete(childId);
        else set.add(childId);
        const kids = state.clean.children[parentId] || [];
        if (kids.length && set.size === kids.length) state.clean.selected.add(parentId);
        else state.clean.selected.delete(parentId);
        renderCleanView();
        return;
      }

      const chk = e.target.closest('[data-clean-check]');
      const row = e.target.closest('.clean-row');
      const id = chk ? chk.dataset.cleanCheck : (row ? row.dataset.cleanId : null);
      if (!id) return;
      const it = state.clean.items.find((x) => x.id === id);
      if (it && it.isMountedImage) {
        toast('该磁盘映像当前已挂载，请先推出后再清理');
        return;
      }
      const nextChecked = it ? cleanParentCheckState(it) !== 'checked' : !state.clean.selected.has(id);
      if (nextChecked) state.clean.selected.add(id);
      else state.clean.selected.delete(id);
      if (state.clean.children[id]) {
        state.clean.childSelected[id] = new Set(nextChecked ? state.clean.children[id].map((c) => c.id) : []);
      }
      renderCleanView();
    });

    $('#docker-tabs').addEventListener('click', (e) => {
      const btn = e.target.closest('button');
      if (!btn) return;
      state.docker.tab = btn.dataset.dockerTab;
      $$('#docker-tabs button').forEach((b) => b.classList.toggle('active', b === btn));
      $('#docker-images-pane').hidden = state.docker.tab !== 'images';
      $('#docker-containers-pane').hidden = state.docker.tab !== 'containers';
      $('#docker-volumes-pane').hidden = state.docker.tab !== 'volumes';
    });
    $('#docker-start-app').addEventListener('click', async () => {
      await call('dockerStartApp');
      toast('正在启动 Docker Desktop，请稍后点右上角刷新');
    });
    $('#docker-prune-builder').addEventListener('click', () => runDockerConfirmAction('builderPrune', '', ''));
    $('#docker-prune-system').addEventListener('click', () => runDockerConfirmAction('systemPrune', '', ''));
    $('#docker-view').addEventListener('click', (e) => {
      const btn = e.target.closest('[data-docker-op]');
      if (!btn) return;
      runDockerConfirmAction(btn.dataset.dockerOp, btn.dataset.dockerTarget, btn.dataset.dockerLabel);
    });

    $('#pip-envs').addEventListener('click', (e) => {
      const item = e.target.closest('.pip-env-item');
      if (item) selectPipEnv(item.dataset.id);
    });
    $('#pip-check').addEventListener('click', checkPipOutdated);

    $('#npm-filters').addEventListener('click', (e) => {
      const btn = e.target.closest('button');
      if (!btn) return;
      state.npm.tab = btn.dataset.npmTab;
      $$('#npm-filters button').forEach((b) => b.classList.toggle('active', b === btn));
      $('#npm-npx-view').hidden = state.npm.tab !== 'npx';
      $('#npm-data-view').hidden = state.npm.tab !== 'data';
    });
    $('#npm-clean-cacache').addEventListener('click', beginCleanCacache);
    $('#npm-npx-body').addEventListener('click', (e) => {
      const del = e.target.closest('[data-npx-del]');
      if (del) beginDeleteNpx(del.dataset.npxDel);
    });
    $('#npm-data-body').addEventListener('click', (e) => {
      const del = e.target.closest('[data-gnx-del]');
      if (del) beginDeleteGitnexus(del.dataset.gnxDel);
    });
    $('#pip-table-body').addEventListener('click', (e) => {
      const up = e.target.closest('[data-pip-upgrade]');
      if (up) { beginPipUpgrade(up.dataset.pipUpgrade); return; }
      const un = e.target.closest('[data-pip-uninstall]');
      if (un) beginPipUninstall(un.dataset.pipUninstall);
    });
    $('#apps-check').addEventListener('click', checkDesktopAppsOutdated);
    $('#apps-history-btn').addEventListener('click', openCleanRecoveryModal);
    $('#apps-table-body').addEventListener('click', (e) => {
      const up = e.target.closest('[data-app-upgrade]');
      if (up) { beginDesktopAppUpgrade(up.dataset.appUpgrade); return; }
      const rev = e.target.closest('[data-app-reveal]');
      if (rev) { call('reveal', { path: rev.dataset.appReveal }); return; }
      const un = e.target.closest('[data-app-uninstall]');
      if (un) beginDesktopAppUninstall(un.dataset.appUninstall);
    });
    $('#btn-batch').addEventListener('click', beginBatchUninstall);

    document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape') {
        const runningBtn = $('#modal-close-log');
        if (runningBtn && runningBtn.disabled) return;   // 任务执行中不允许 Esc 关闭
        if ($('#modal-root').innerHTML) closeModal();
        else closeDrawer();
      }
      if ((e.metaKey || e.ctrlKey) && e.key === 'f') {
        e.preventDefault();
        $('#search').focus();
      }
    });
  }

  /* ---------------- 视图与左侧菜单联动 ---------------- */

  function switchView(view) {
    const prevView = state.view;
    if (prevView === 'clean' && view !== 'clean') {
      if (state.clean.scanning) {
        call('cleanCancelScan').catch(() => {});
        state.clean.scanning = false;
      }
      if (state.clean.git.scanning) {
        call('cancelGitScan').catch(() => {});
        state.clean.git.scanning = false;
      }
    }
    if (prevView === 'apps' && view !== 'apps' && state.apps.sizing) {
      call('cancelDesktopSizes').catch(() => {});
      state.apps.sizing = false;
    }
    if ((prevView === 'list' || prevView === 'cluster') && view !== 'list' && view !== 'cluster' && state.sizing) {
      call('cancelBrewSizes').catch(() => {});
      state.sizing = false;
    }
    if (prevView === 'memory' && view !== 'memory') {
      stopMemoryPolling();
    }
    if (prevView !== view) {
      if (prevView === 'apps') $('#apps-table-body').innerHTML = '';
      if (prevView === 'clean') $('#clean-table-body').innerHTML = '';
      if (prevView === 'memory') $('#mem-table-body').innerHTML = '';
      if (prevView === 'docker') {
        $('#docker-images-body').innerHTML = '';
        $('#docker-containers-body').innerHTML = '';
        $('#docker-volumes-body').innerHTML = '';
      }
      call('setActiveTab', { tab: view }).catch(() => {});
    }
    state.view = view;
    $$('#view-switch button').forEach((b) => b.classList.toggle('active', b.dataset.view === view));
    $('#list-view').hidden = view !== 'list';
    $('#cluster-view').hidden = view !== 'cluster';
    $('#apps-view').hidden = view !== 'apps';
    $('#clean-view').hidden = view !== 'clean';
    $('#docker-view').hidden = view !== 'docker';
    $('#memory-view').hidden = view !== 'memory';
    $('#pip-view').hidden = view !== 'pip';
    $('#npm-view').hidden = view !== 'npm';

    const searchAvailable = view === 'list' || view === 'cluster' || view === 'apps' || view === 'clean' || view === 'docker' || view === 'memory';
    const searchInput = $('#search');
    searchInput.disabled = !searchAvailable;
    searchInput.closest('.search-box').classList.toggle('search-disabled', !searchAvailable);
    searchInput.placeholder = searchAvailable ? '搜索名称、描述或路径' : '当前视图不支持搜索';
    $('#search-clear').hidden = !searchAvailable || !state.query;

    if (view === 'apps') {
      if (!state.apps.loaded) loadDesktopApps();
      else renderDesktopApps();
    }
    if (view === 'clean') {
      if ((state.clean.cat === 'git' && !state.clean.git.loaded) || (state.clean.cat !== 'git' && !state.clean.loaded)) {
        loadCleanActiveTab();
      } else {
        renderCleanView();
      }
    }
    if (view === 'docker') {
      if (!state.docker.loaded) loadDockerOverview();
      else renderDockerView();
    }
    if (view === 'memory') {
      loadMemorySnapshot();
      startMemoryPolling();
    }
    if (view === 'pip' && !state.pip.envs.length) {
      loadPipEnvironments();
    }
    if (view === 'npm' && !state.npm.loaded) {
      loadNpmOverview();
    }
  }

  async function refreshNpm() {
    await loadNpmOverview();
  }

  async function refreshPip() {
    await loadPipEnvironments();
    const cur = state.pip.current;
    if (!cur) return;
    if (state.pip.envs.some((e) => e.id === cur.id)) {
      state.pip.current = state.pip.envs.find((e) => e.id === cur.id) || cur;
      await loadPipPackages();
    } else if (state.pip.envs.length) {
      selectPipEnv(state.pip.envs[0].id);
    } else {
      state.pip.current = null;
      renderPipEnvs();
      $('#pip-env-title').textContent = '选择左侧环境';
      $('#pip-env-path').textContent = '';
      $('#pip-check').disabled = true;
      $('#pip-table-body').innerHTML = '<div class="pip-loading">未发现 Python 环境</div>';
    }
  }

  function setFilter(filter) {
    if (state.view !== 'list') switchView('list');
    state.filter = filter;
    $$('#list-filters .list-filter-pill').forEach((el) => el.classList.toggle('active', el.dataset.filter === filter));
    renderTable();
  }

  /* ---------------- 启动 ---------------- */

  async function boot() {
    bindEvents();
    call('appInfo').then((info) => {
      if (info && info.version) state.appVersion = info.version;
    }).catch(() => {});
    $('#table-body').innerHTML = '<div class="loading-block"><div class="spinner"></div><div>正在读取 Homebrew 数据…</div></div>';

    // 左侧全局纵览卡片点击快捷跳转对应菜单
    $('#stats').addEventListener('click', (e) => {
      const card = e.target.closest('.stat-card');
      if (!card) return;
      if (card.dataset.jumpFilter) {
        setFilter(card.dataset.jumpFilter);
      } else if (card.dataset.jumpView) {
        switchView(card.dataset.jumpView);
      }
    });

    try {
      await scan();
    } catch (err) {
      setStatus(`启动失败：${err.message}`, 'error');
      $('#table-body').innerHTML = `<div class="loading-block"><div>读取失败</div><div style="font-size:11px">${esc(err.message)}</div></div>`;
    }
  }

  /* ---------------- 内存管理 ---------------- */

  function iconURL(appPath, px = 64) {
    if (!appPath) return '';
    return `brew-icon://app?path=${encodeURIComponent(appPath)}&px=${px}`;
  }

  function startMemoryPolling() {
    stopMemoryPolling();
    if (state.memory.paused) return;
    state.memory.timer = setInterval(() => {
      if (state.view === 'memory' && !document.hidden && !state.memory.paused) {
        loadMemorySnapshot({ silent: true });
      }
    }, 5000);
  }

  function stopMemoryPolling() {
    if (state.memory.timer) {
      clearInterval(state.memory.timer);
      state.memory.timer = null;
    }
  }

  async function loadMemorySnapshot(opts = {}) {
    const { silent = false } = opts;
    if (state.memory.loading) return;

    if (silent) {
      state.memory.loading = true;
      try {
        const snap = await call('memorySnapshot', { mode: state.memory.mode });
        state.memory.snapshot = snap;
        state.memory.loaded = true;
        const idx = Number(snap.pressureIndex || 0);
        state.memory.history.push(idx);
        if (state.memory.history.length > 28) state.memory.history.shift();
        renderMemoryDashboard(snap);
        renderMemoryTable();
      } catch (_) {
        // 静默后台轮询失败不打断当前状态栏
      } finally {
        state.memory.loading = false;
      }
      return;
    }

    const isInitial = !state.memory.loaded;
    await runProgressiveStream({
      action: 'memorySnapshot',
      args: { mode: state.memory.mode },
      body: $('#mem-table-body'),
      isScanning: () => state.memory.loading,
      setScanning: (v) => { state.memory.loading = v; },
      showLoading: true,
      loadingText: isInitial ? '正在读取系统内存与进程快照…' : '正在刷新内存与进程列表…',
      busyStatus: '正在采集系统内存与进程状态…',
      progressLabel: '正在采集进程内存',
      failLabel: '读取内存失败',
      onEvent: (ev) => {
        if (ev.phase === 'skeleton') {
          const idx = Number(ev.pressureIndex || 0);
          if (!state.memory.history.length) state.memory.history.push(idx);
          renderMemoryDashboard(ev);
          setStatus('已读取物理内存概览，正在枚举进程…', 'busy');
        }
      },
      onComplete: (snap) => {
        if (!snap) return;
        state.memory.snapshot = snap;
        state.memory.loaded = true;
        const idx = Number(snap.pressureIndex || 0);
        state.memory.history.push(idx);
        if (state.memory.history.length > 28) state.memory.history.shift();
        renderMemoryDashboard(snap);
        renderMemoryTable();
        setStatus(`内存已用 ${fmtBytes(snap.usedBytes || 0)} / ${fmtBytes(snap.totalBytes || 0)} · ${snap.appCount || 0} 个应用 · ${snap.processCount || 0} 个进程`, 'ok');
      }
    });
  }

  function renderMemoryDashboard(snapOverride) {
    const s = snapOverride || state.memory.snapshot;
    if (!s) return;
    const total = Math.max(1, Number(s.totalBytes || 1));
    const appB = Number(s.appBytes || 0);
    const wiredB = Number(s.wiredBytes || 0);
    const compB = Number(s.compressedBytes || 0);
    const cachedB = Number(s.cachedBytes || 0);
    const freeB = Number(s.freeBytes || 0);

    $('#mem-total-title').textContent = `物理内存构成（${fmtBytes(total)}）`;
    $('#mem-free-text').textContent = `可用 ${fmtBytes(freeB)}`;
    $('#mem-seg-app').style.width = `${Math.min(100, (appB / total) * 100)}%`;
    $('#mem-seg-wired').style.width = `${Math.min(100, (wiredB / total) * 100)}%`;
    $('#mem-seg-comp').style.width = `${Math.min(100, (compB / total) * 100)}%`;
    $('#mem-seg-cached').style.width = `${Math.min(100, (cachedB / total) * 100)}%`;

    $('#mem-lg-app').textContent = fmtBytes(appB);
    $('#mem-lg-wired').textContent = fmtBytes(wiredB);
    $('#mem-lg-comp').textContent = fmtBytes(compB);
    $('#mem-lg-cached').textContent = fmtBytes(cachedB);

    const lvl = Number(s.pressureLevel || 1);
    const pIdx = Number(s.pressureIndex || 0);
    const badge = $('#mem-pressure-badge');
    badge.className = 'mem-pressure-pill ' + (lvl >= 4 ? 'pressure-critical' : lvl === 2 ? 'pressure-warn' : 'pressure-normal');
    badge.textContent = lvl >= 4 ? '压力严重' : lvl === 2 ? '压力偏高' : '压力正常';

    $('#mem-counts-meta').textContent = `${s.appCount || 0} 应用 · ${s.processCount || 0} 进程 · 2s 采样`;
    $('#mem-swap-detail').textContent = `Swap 已用：${fmtBytes(s.swapUsedBytes || 0)} / ${fmtBytes(s.swapTotalBytes || 0)}`;
    $('#mem-pressure-pct').textContent = `压力指数：${pIdx}%`;

    const hist = state.memory.history.length > 1 ? state.memory.history : [pIdx, pIdx];
    const pts = hist.map((v, i) => `${(i / (hist.length - 1)) * 300},${44 - (Math.min(100, v) / 100) * 40}`).join(' ');
    const stroke = lvl >= 4 ? 'var(--red)' : lvl === 2 ? 'var(--orange)' : 'var(--green)';
    $('#mem-spark-svg').innerHTML = `<polyline fill="none" stroke="${stroke}" stroke-width="2" points="${pts}" />`;
  }

  function memLevelBadge(lv) {
    if (lv === 'L0') return '<span class="mem-badge l0">L0 安全可退</span>';
    if (lv === 'L1') return '<span class="mem-badge l1">L1 后台/Helper</span>';
    if (lv === 'L2') return '<span class="mem-badge l2">L2 桌面组件</span>';
    return '<span class="mem-badge l3">🔒 L3 系统保护</span>';
  }

  function getFilteredMemoryRows() {
    const s = state.memory.snapshot;
    if (!s) return [];
    const raw = state.memory.mode === 'apps' ? (s.apps || []) : (s.processes || []);
    const q = (state.query || '').trim().toLowerCase();
    const flt = state.memory.filter;

    const filtered = raw.filter((it) => {
      if (flt === 'L0' && it.level !== 'L0') return false;
      if (flt === 'L1' && it.level !== 'L1') return false;
      if (flt === 'L3' && it.level !== 'L3') return false;
      if (flt === 'heavy' && Number(it.memBytes || 0) < 500 * 1024 * 1024) return false;
      if (q) {
        const selfMatch = `${it.name || ''} ${it.procName || ''} ${it.bundleId || ''} ${it.execPath || ''} ${it.pid || ''}`.toLowerCase().includes(q);
        const childMatch = Array.isArray(it.children) && it.children.some((c) => `${c.name || ''} ${c.pid || ''}`.toLowerCase().includes(q));
        if (!selfMatch && !childMatch) return false;
      }
      return true;
    });

    return sortList(filtered, state.memory.sort, {
      name: (it) => String(it.name || '').toLowerCase(),
      pid: (it) => Number(it.pid || 0),
      cpu: (it) => Number(it.cpu || 0),
      mem: (it) => Number(it.memBytes || 0),
    });
  }

  function renderMemoryTable() {
    const rows = getFilteredMemoryRows();
    const body = $('#mem-table-body');
    const q = (state.query || '').trim().toLowerCase();
    if (!rows.length) {
      body.innerHTML = `<div class="loading-block"><div>${q ? `没有匹配“${esc(state.query.trim())}”的进程或应用` : '没有匹配的进程或应用'}</div></div>`;
      updateMemoryBottomBar();
      return;
    }

    const html = [];
    for (const it of rows) {
      const pid = Number(it.pid);
      const locked = it.level === 'L3';
      const hasKids = state.memory.mode === 'apps' && Array.isArray(it.children) && it.children.length > 0;
      const childMatched = q && hasKids && it.children.some((c) => `${c.name || ''} ${c.pid || ''}`.toLowerCase().includes(q));
      const isExp = state.memory.expanded.has(it.key || String(pid)) || childMatched;
      const checked = state.memory.selected.has(pid) ? 'checked' : '';
      const resolvedIcon = it.iconPath ? iconURL(it.iconPath, 64) : (it.icon || '');
      const iconHtml = resolvedIcon
        ? `<img class="mem-app-icon" src="${esc(resolvedIcon)}" loading="lazy" decoding="async" alt="">`
        : `<span class="mem-app-fallback">${esc((it.name || '?').slice(0, 2).toUpperCase())}</span>`;
      const sub = state.memory.mode === 'apps' && it.processCount > 1
        ? `含 ${it.processCount} 个进程`
        : (it.bundleId || it.execPath || '');

      html.push(`
        <div class="mem-row ${state.memory.selected.has(pid) ? 'selected' : ''}" data-row-key="mem-${pid}" data-pid="${pid}">
          <div><input type="checkbox" class="mem-chk" data-pid="${pid}" ${checked} ${locked ? 'disabled' : ''}></div>
          <div class="mem-proc-cell">
            ${hasKids
              ? `<button class="mem-expand-btn" data-expand="${esc(it.key || String(pid))}">${isExp ? '▾' : '▸'}</button>`
              : '<span style="width:18px;flex-shrink:0"></span>'}
            ${iconHtml}
            <div style="min-width:0">
              <div class="mem-proc-title">${esc(it.name)}</div>
              ${sub ? `<div class="mem-proc-sub">${esc(sub)}</div>` : ''}
            </div>
          </div>
          <div class="num mono">${pid}</div>
          <div class="num mono"><strong>${fmtBytes(it.memBytes || 0)}</strong></div>
          <div class="num mono">${Number(it.cpu || 0).toFixed(1)}%</div>
          <div>${memLevelBadge(it.level)}</div>
          <div class="mem-row-ops">
            ${locked
              ? '<span style="font-size:11px;color:var(--text-3)">系统保护</span>'
              : `<button class="btn ghost sm" data-mem-kill="${pid}" data-mode="graceful" data-name="${esc(it.name)}" data-level="${it.level}">${it.level === 'L1' ? '释放' : '退出'}</button>
                 <button class="btn danger sm" data-mem-kill="${pid}" data-mode="force" data-name="${esc(it.name)}" data-level="${it.level}">强杀</button>`}
          </div>
        </div>
      `);

      if (hasKids && isExp) {
        for (const ch of it.children) {
          const cPid = Number(ch.pid);
          const cLocked = ch.level === 'L3';
          const cChk = state.memory.selected.has(cPid) ? 'checked' : '';
          html.push(`
            <div class="mem-row child-row ${state.memory.selected.has(cPid) ? 'selected' : ''}" data-pid="${cPid}">
              <div><input type="checkbox" class="mem-chk" data-pid="${cPid}" ${cChk} ${cLocked ? 'disabled' : ''}></div>
              <div class="mem-proc-cell" style="padding-left:26px">
                <span style="color:var(--text-3)">└</span>
                <div class="mem-proc-title">${esc(ch.name)}</div>
              </div>
              <div class="num mono">${cPid}</div>
              <div class="num mono">${fmtBytes(ch.memBytes || 0)}</div>
              <div class="num mono">${Number(ch.cpu || 0).toFixed(1)}%</div>
              <div>${memLevelBadge(ch.level)}</div>
              <div class="mem-row-ops">
                ${cLocked ? '' : `<button class="btn ghost sm" data-mem-kill="${cPid}" data-mode="graceful" data-name="${esc(ch.name)}" data-level="${ch.level}">释放 Helper</button>`}
              </div>
            </div>
          `);
        }
      }
    }
    body.innerHTML = html.join('');
    updateMemoryBottomBar();
  }

  function findMemoryMemByPid(pid) {
    const s = state.memory.snapshot;
    if (!s) return 0;
    const p = (s.processes || []).find((x) => Number(x.pid) === pid);
    if (p) return Number(p.memBytes || 0);
    const a = (s.apps || []).find((x) => Number(x.pid) === pid);
    return a ? Number(a.memBytes || 0) : 0;
  }

  function updateMemoryBottomBar() {
    let cnt = 0;
    let total = 0;
    for (const pid of state.memory.selected) {
      cnt++;
      total += findMemoryMemByPid(pid);
    }
    $('#mem-bottom-info').innerHTML = `已选 <strong>${cnt}</strong> 项 · 预计释放 <strong>${fmtBytes(total)}</strong>`;
    $('#mem-btn-batch-graceful').disabled = cnt === 0;
    $('#mem-btn-batch-force').disabled = cnt === 0;
  }

  function findMemoryIdentityByPid(pid) {
    const s = state.memory.snapshot;
    if (!s) return null;
    const p = (s.processes || []).find((x) => Number(x.pid) === pid);
    if (p && p.identity) return p.identity;
    for (const a of (s.apps || [])) {
      if (Number(a.pid) === pid && a.leaderIdentity) return a.leaderIdentity;
      if (Array.isArray(a.children)) {
        const ch = a.children.find((c) => Number(c.pid) === pid);
        if (ch && ch.identity) return ch.identity;
      }
    }
    return null;
  }

  async function executeMemoryTerminate(pid, mode, name, level) {
    if (level === 'L3') {
      setStatus('已拦截：系统红线进程禁止终止', 'error');
      return;
    }
    if (level === 'L2' || mode === 'force') {
      const ok = await new Promise((resolveConfirm) => {
        showModal({
          title: mode === 'force' ? `强制结束「${name}」？` : `操作关键组件「${name}」？`,
          sub: `PID: ${pid} · 安全等级 ${level}`,
          body: `<div class="notice warn">${mode === 'force' ? '强制结束（SIGKILL）不会触发保存提示，可能导致未保存内容丢失。' : '该组件属于桌面关键界面进程，结束后系统可能会自动重建。'}</div>`,
          actions: `<button class="btn ghost" id="mem-confirm-cancel">取消</button><button class="btn danger" id="mem-confirm-ok">确认执行</button>`,
        });
        $('#mem-confirm-cancel').addEventListener('click', () => { closeModal(); resolveConfirm(false); });
        $('#mem-confirm-ok').addEventListener('click', () => { closeModal(); resolveConfirm(true); });
      });
      if (!ok) return;
    }
    const identity = findMemoryIdentityByPid(pid);
    const res = await call('memoryTerminate', { pid, mode, identity });
    if (res.ok) {
      state.memory.selected.delete(pid);
      const msg = `已释放「${name}」（约 ${fmtBytes(res.freedBytes || 0)}）`;
      toast(msg);
      setStatus(msg, 'ok');
      await loadMemorySnapshot({ silent: false });
    } else {
      toast(res.error || '操作失败');
      setStatus(res.error || '操作失败', 'error');
    }
  }

  function openSmartCleanModal() {
    const s = state.memory.snapshot;
    if (!s) return;
    const candidates = (s.processes || [])
      .filter((p) => p.level === 'L1' && Number(p.memBytes || 0) >= 350 * 1024 * 1024)
      .slice(0, 16);

    const listHtml = candidates.length
      ? candidates.map((c) => `
          <label class="impact-row" style="cursor:pointer">
            <span style="display:flex;align-items:center;gap:6px"><input type="checkbox" class="mem-smart-chk" value="${c.pid}" checked><span>${esc(c.name)} <span class="mono" style="color:var(--text-3)">#${c.pid}</span></span></span>
            <span class="value mono">${fmtBytes(c.memBytes || 0)}</span>
          </label>`).join('')
      : '<div class="notice info">当前没有超过 350 MB 的高膨胀后台 / Helper 进程。</div>';

    showModal({
      title: '一键智能清理内存',
      sub: '已自动过滤 L2/L3 系统关键进程，仅安全释放高膨胀后台 / Helper 子进程（附带 PID 复用校验）',
      body: `<div style="max-height:240px;overflow-y:auto">${listHtml}</div>`,
      actions: '<button class="btn ghost" id="mem-smart-cancel">取消</button><button class="btn primary" id="mem-smart-ok">立即释放</button>',
    });

    $('#mem-smart-cancel').addEventListener('click', closeModal);
    $('#mem-smart-ok').addEventListener('click', async () => {
      const targets = Array.from(document.querySelectorAll('.mem-smart-chk:checked')).map((el) => {
        const pid = Number(el.value);
        return { pid, identity: findMemoryIdentityByPid(pid) };
      });
      closeModal();
      if (!targets.length) return;
      setStatus('正在执行智能内存释放…', 'loading');
      try {
        const res = await call('memoryBatchClean', { targets, mode: 'graceful' });
        const msg = `已释放 ${res.terminatedCount || 0} 个进程（约 ${fmtBytes(res.freedBytes || 0)}）`;
        toast(msg);
        setStatus(msg, 'ok');
        await loadMemorySnapshot({ silent: false });
      } catch (err) {
        toast(`内存清理失败：${err.message}`);
        setStatus(`内存清理失败：${err.message}`, 'error');
      }
    });
  }

  function bindMemoryEvents() {
    $('#mem-mode-switch').addEventListener('click', (e) => {
      const btn = e.target.closest('button');
      if (!btn) return;
      state.memory.mode = btn.dataset.mode;
      $$('#mem-mode-switch button').forEach((b) => b.classList.toggle('active', b === btn));
      state.memory.selected.clear();
      renderMemoryTable();
    });

    $('#mem-filter-pills').addEventListener('click', (e) => {
      const btn = e.target.closest('.list-filter-pill');
      if (!btn) return;
      state.memory.filter = btn.dataset.filter;
      $$('#mem-filter-pills .list-filter-pill').forEach((b) => b.classList.toggle('active', b === btn));
      renderMemoryTable();
    });

    $('#mem-table-body').addEventListener('click', (e) => {
      const exp = e.target.closest('[data-expand]');
      if (exp) {
        const k = exp.dataset.expand;
        if (state.memory.expanded.has(k)) state.memory.expanded.delete(k);
        else state.memory.expanded.add(k);
        renderMemoryTable();
        return;
      }
      const killBtn = e.target.closest('[data-mem-kill]');
      if (killBtn) {
        executeMemoryTerminate(
          Number(killBtn.dataset.memKill),
          killBtn.dataset.mode,
          killBtn.dataset.name,
          killBtn.dataset.level
        );
      }
    });

    $('#mem-table-body').addEventListener('change', (e) => {
      if (!e.target.classList.contains('mem-chk')) return;
      const pid = Number(e.target.dataset.pid);
      if (e.target.checked) state.memory.selected.add(pid);
      else state.memory.selected.delete(pid);
      renderMemoryTable();
    });

    $('#mem-chk-all').addEventListener('change', (e) => {
      state.memory.selected.clear();
      if (e.target.checked) {
        getFilteredMemoryRows()
          .filter((it) => it.level !== 'L3' && it.level !== 'L2')
          .forEach((it) => state.memory.selected.add(Number(it.pid)));
      }
      renderMemoryTable();
    });

    $('#mem-btn-pause').addEventListener('click', (e) => {
      state.memory.paused = !state.memory.paused;
      e.target.textContent = state.memory.paused ? '恢复采样' : '暂停采样';
      if (state.memory.paused) stopMemoryPolling();
      else startMemoryPolling();
    });

    $('#mem-btn-smart-clean').addEventListener('click', openSmartCleanModal);

    $('#mem-btn-batch-graceful').addEventListener('click', async () => {
      const targets = Array.from(state.memory.selected).map((pid) => ({ pid, identity: findMemoryIdentityByPid(pid) }));
      if (!targets.length) return;
      const res = await call('memoryBatchClean', { targets, mode: 'graceful' });
      state.memory.selected.clear();
      const msg = `批量退出 ${res.terminatedCount || 0} 项（约 ${fmtBytes(res.freedBytes || 0)}）`;
      toast(msg);
      setStatus(msg, 'ok');
      await loadMemorySnapshot({ silent: false });
    });

    $('#mem-btn-batch-force').addEventListener('click', async () => {
      const targets = Array.from(state.memory.selected).map((pid) => ({ pid, identity: findMemoryIdentityByPid(pid) }));
      if (!targets.length) return;
      const res = await call('memoryBatchClean', { targets, mode: 'force' });
      state.memory.selected.clear();
      const msg = `批量强制结束 ${res.terminatedCount || 0} 项（约 ${fmtBytes(res.freedBytes || 0)}）`;
      toast(msg);
      setStatus(msg, 'ok');
      await loadMemorySnapshot({ silent: false });
    });

    if (window.__brew) {
      window.__brew.onMemoryPressure = (level) => {
        if (state.view !== 'clean') {
          state.clean.children = {};
          if (level === 'critical') {
            state.clean.items = [];
            state.clean.loaded = false;
          }
        }
        if (state.view !== 'memory') {
          state.memory.snapshot = null;
          state.memory.history = [];
          state.memory.loaded = false;
        }
        if (state.view !== 'apps' && level === 'critical') {
          state.apps.list = [];
          state.apps.loaded = false;
        }
        if (level === 'critical' && window.__activeLogBuffer) {
          window.__activeLogBuffer.clear();
        }
      };
    }

    document.addEventListener('visibilitychange', () => {
      if (document.hidden) {
        stopMemoryPolling();
      } else if (state.view === 'memory' && !state.memory.paused) {
        startMemoryPolling();
      }
    });
  }

  window.addEventListener('error', (e) => {
    const msg = (e && (e.error && e.error.stack || e.message)) || 'unknown error';
    console.error('界面异常', msg);
    call('logError', { message: String(msg) }).catch(() => {});
  });

  boot();
})();