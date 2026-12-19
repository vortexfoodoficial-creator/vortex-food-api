// supabase.js - Módulo central de conexão, persistência e sincronização do Vortex Food
const SUPABASE_URL = 'https://oasxlmfwkkubabyvqama.supabase.co';
const SUPABASE_ANON_KEY = 'sb_publishable_r3Ob9dbgz52-_ziLLe9-_w_wvimzPkk';

// Armazenamento local separado por estabelecimento e funcionário.
// Preferências visuais ficam no dispositivo; impressora é compartilhada entre
// funcionários da mesma loja naquele aparelho.
(function installVortexStoreStorage() {
  if (window.__VORTEX_STORE_STORAGE_INSTALLED) return;
  window.__VORTEX_STORE_STORAGE_INSTALLED = true;
  const proto = Storage.prototype;
  const nativeGet = proto.getItem;
  const nativeSet = proto.setItem;
  const nativeRemove = proto.removeItem;
  const nativeKey = proto.key;
  const deviceKeys = new Set(['vortex_active_printer','vortex_printer_settings','vortex_store_logo']);
  const isTenantKey = key => String(key).startsWith('vortex_') && key !== 'vortex_theme';
  const scopedKey = key => {
    if (!window.VORTEX_ACTIVE_STORE_ID) return null;
    if (deviceKeys.has(String(key))) {
      return 'vortex_store_' + window.VORTEX_ACTIVE_STORE_ID + '::device::' + key;
    }
    if (!window.VORTEX_ACTIVE_USER_ID) return null;
    return 'vortex_store_' + window.VORTEX_ACTIVE_STORE_ID + '::' + window.VORTEX_ACTIVE_USER_ID + '::' + key;
  };

  // Antes da identificação da loja, dados operacionais não são lidos nem gravados.
  // Isso impede que dados de demonstração ou de uma sessão sem login sejam
  // transferidos acidentalmente para o primeiro estabelecimento conectado.
  proto.getItem = function(key) {
    if (this === window.localStorage && isTenantKey(key)) {
      const targetKey = scopedKey(key);
      if (!targetKey) return null;
      return nativeGet.call(this, targetKey);
    }
    return nativeGet.call(this, key);
  };
  proto.setItem = function(key, value) {
    if (this === window.localStorage && isTenantKey(key)) {
      const targetKey = scopedKey(key);
      if (!targetKey) return;
      return nativeSet.call(this, targetKey, value);
    }
    return nativeSet.call(this, key, value);
  };
  proto.removeItem = function(key) {
    if (this === window.localStorage && isTenantKey(key)) {
      const targetKey = scopedKey(key);
      if (!targetKey) return;
      return nativeRemove.call(this, targetKey);
    }
    return nativeRemove.call(this, key);
  };

  window.VortexStoreStorage = {
    setStoreId(storeId, userId, role) {
      if (!storeId || !userId) return;
      const normalizedStore = String(storeId);
      const normalizedUser = String(userId);
      const changedUser = window.VORTEX_ACTIVE_USER_ID !== normalizedUser;
      window.VORTEX_ACTIVE_STORE_ID = normalizedStore;
      window.VORTEX_ACTIVE_USER_ID = normalizedUser;

      // Configurações da impressora e logotipo local são compartilhados pelo aparelho dentro da loja, não por funcionário.
      const devicePrefix = 'vortex_store_' + normalizedStore + '::device::';
      const userPrefixForDevice = 'vortex_store_' + normalizedStore + '::' + normalizedUser + '::';
      for (const key of deviceKeys) {
        const deviceKey = devicePrefix + key;
        const userKey = userPrefixForDevice + key;
        if (nativeGet.call(window.localStorage, deviceKey) === null) {
          const userValue = nativeGet.call(window.localStorage, userKey);
          const legacyValue = nativeGet.call(window.localStorage, key);
          if (userValue !== null) nativeSet.call(window.localStorage, deviceKey, userValue);
          else if (legacyValue !== null) nativeSet.call(window.localStorage, deviceKey, legacyValue);
        }
      }

      // Migra o cache antigo (somente loja) para a conta do proprietário.
      // Funcionários nunca herdam caches deixados por outra conta no dispositivo.
      if (role === 'owner' && changedUser) {
        const legacyPrefix = 'vortex_store_' + normalizedStore + '::';
        const userPrefix = legacyPrefix + normalizedUser + '::';
        const storage = window.localStorage;
        for (let i = storage.length - 1; i >= 0; i--) {
          const oldKey = nativeKey.call(storage, i);
          if (!oldKey || !oldKey.startsWith(legacyPrefix) || oldKey.startsWith(userPrefix) || oldKey.startsWith(devicePrefix)) continue;
          const suffix = oldKey.slice(legacyPrefix.length);
          const newKey = userPrefix + suffix;
          if (nativeGet.call(storage, newKey) === null) {
            nativeSet.call(storage, newKey, nativeGet.call(storage, oldKey));
          }
        }
      }
    },
    clearSession() {
      window.VORTEX_ACTIVE_STORE_ID = null;
      window.VORTEX_ACTIVE_USER_ID = null;
      window.VORTEX_AUTH_CONTEXT = null;
    },
    getStoreId() {
      return window.VORTEX_ACTIVE_STORE_ID || null;
    }
  };
})();

function vortexCreateTabAuthId() {
  return window.crypto && typeof window.crypto.randomUUID === 'function'
    ? window.crypto.randomUUID()
    : Date.now().toString(36) + '-' + Math.random().toString(36).slice(2) + '-' + Math.random().toString(36).slice(2);
}

function vortexWriteTabAuthId(tabId) {
  const id = String(tabId || '').trim();
  if (!/^[A-Za-z0-9_-]{16,80}$/.test(id)) throw new Error('Identificador de aba inválido.');
  window.__VORTEX_TAB_AUTH_ID = id;
  try { window.sessionStorage.setItem('vortex_auth_tab_storage_key_v3', id); } catch (error) {}
  // Mantém uma cópia de recuperação legada, mas a URL é a fonte persistente
  // principal e acompanha a aba durante navegação e restauração do navegador.
  try { window.name = 'vortex-food-tab-auth-v3:' + id; } catch (error) {}
  try {
    const url = new URL(window.location.href);
    if (url.searchParams.get('vf_tab') !== id) {
      url.searchParams.set('vf_tab', id);
      window.history.replaceState(window.history.state, '', url.pathname + url.search + url.hash);
    }
  } catch (error) {
    console.warn('Não foi possível persistir a identidade desta aba na URL:', error);
  }
  return id;
}

function getVortexTabAuthStorageKey() {
  const storageKeyPrefix = 'vortex-food-auth-v3-';
  let tabId = '';
  try {
    const url = new URL(window.location.href);
    const urlId = url.searchParams.get('vf_tab') || '';
    const sessionId = window.sessionStorage.getItem('vortex_auth_tab_storage_key_v3') || '';
    const namePrefix = 'vortex-food-tab-auth-v3:';
    const nameId = typeof window.name === 'string' && window.name.startsWith(namePrefix)
      ? window.name.slice(namePrefix.length)
      : '';
    // Migração compatível: recupera a identidade v2 da mesma aba para copiar
    // apenas a sessão v2 correspondente, sem copiar tokens de outras abas.
    const previousSessionId = window.sessionStorage.getItem('vortex_auth_tab_storage_key_v2') || '';
    const previousNamePrefix = 'vortex-food-tab-auth-v2:';
    const previousNameId = typeof window.name === 'string' && window.name.startsWith(previousNamePrefix)
      ? window.name.slice(previousNamePrefix.length)
      : '';
    // A URL sobrevive à restauração de abas e é a fonte de verdade.
    // sessionStorage/window.name servem apenas como recuperação em URLs antigas.
    tabId = /^[A-Za-z0-9_-]{16,80}$/.test(urlId) ? urlId
      : /^[A-Za-z0-9_-]{16,80}$/.test(sessionId) ? sessionId
      : /^[A-Za-z0-9_-]{16,80}$/.test(nameId) ? nameId
      : /^[A-Za-z0-9_-]{16,80}$/.test(previousSessionId) ? previousSessionId
      : /^[A-Za-z0-9_-]{16,80}$/.test(previousNameId) ? previousNameId
      : vortexCreateTabAuthId();
  } catch (error) {
    tabId = vortexCreateTabAuthId();
  }
  vortexWriteTabAuthId(tabId);
  return storageKeyPrefix + tabId;
}

function vortexRotateTabAuthIdentity() {
  // Login sempre começa com uma identidade nova. Isso impede que uma aba
  // duplicada, que herdou a URL de outra conta, sobrescreva a sessão original.
  if (window.supabaseClient) {
    throw new Error('A identidade desta aba já foi inicializada. Abra o login em uma aba independente.');
  }
  const id = vortexCreateTabAuthId();
  vortexWriteTabAuthId(id);
  VORTEX_TAB_AUTH_STORAGE_KEY = 'vortex-food-auth-v3-' + id;
  return id;
}

function vortexTabUrl(target) {
  const url = new URL(String(target || ''), window.location.href);
  if (url.origin === window.location.origin && window.__VORTEX_TAB_AUTH_ID) {
    url.searchParams.set('vf_tab', window.__VORTEX_TAB_AUTH_ID);
  }
  return url.href;
}

function vortexInstallTabNavigation() {
  if (window.__VORTEX_TAB_NAVIGATION_INSTALLED) return;
  window.__VORTEX_TAB_NAVIGATION_INSTALLED = true;
  document.addEventListener('click', function(event) {
    const target = event.target;
    const anchor = target && typeof target.closest === 'function' ? target.closest('a[href]') : null;
    if (!anchor || anchor.hasAttribute('download')) return;
    const rawHref = anchor.getAttribute('href') || '';
    if (!rawHref || rawHref.startsWith('#') || /^(?:mailto:|tel:|javascript:)/i.test(rawHref)) return;
    try {
      const url = new URL(rawHref, window.location.href);
      if (url.origin !== window.location.origin) return;
      if (window.__VORTEX_TAB_AUTH_ID) {
        url.searchParams.set('vf_tab', window.__VORTEX_TAB_AUTH_ID);
        anchor.href = url.href;
      }
    } catch (error) {}
  }, true);
}

// Inicializa a identidade antes dos módulos registrarem seus próprios eventos.
// O parâmetro vf_tab mantém a sessão ligada à aba mesmo após fechar/reabrir o Brave.
let VORTEX_TAB_AUTH_STORAGE_KEY = getVortexTabAuthStorageKey();
vortexInstallTabNavigation();

function getSupabase() {
  if (window.supabaseClient) return window.supabaseClient;

  if (window.supabase && typeof window.supabase.createClient === 'function') {
    const tabStorageKey = VORTEX_TAB_AUTH_STORAGE_KEY;
    // Migra a sessão v2 da mesma aba para a chave v3. Não migra o antigo
    // sessionStorage v1, pois ele podia ter sido compartilhado por abas duplicadas.
    try {
      const tabId = window.__VORTEX_TAB_AUTH_ID;
      const previousKey = 'vortex-food-auth-v2-' + tabId;
      if (window.localStorage.getItem(tabStorageKey) === null) {
        const previousValue = window.localStorage.getItem(previousKey);
        if (previousValue) {
          const previousSession = JSON.parse(previousValue);
          if (previousSession && previousSession.access_token && previousSession.refresh_token) {
            window.localStorage.setItem(tabStorageKey, previousValue);
          }
        }
      }
    } catch (migrationError) {
      console.warn('Não foi possível migrar a sessão anterior desta aba:', migrationError);
    }
    window.supabaseClient = window.supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
      auth: {
        persistSession: true,
        autoRefreshToken: true,
        detectSessionInUrl: true,
        storage: window.localStorage,
        storageKey: tabStorageKey
      }
    });
    return window.supabaseClient;
  }

  console.warn('SDK do Supabase ainda não foi carregado pelo navegador.');
  return null;
}

// Configurações do Estabelecimento
async function dbSaveStoreSettings(settingsData) {
  const supabase = getSupabase();
  if (!supabase) return { error: 'Supabase não inicializado' };
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { error: new Error('Estabelecimento ativo não identificado.') };

  const record = {
    store_id: storeId,
    id: 1,
    store_name: settingsData.store_name || settingsData.nome || 'Vortex Food',
    store_address: settingsData.store_address || settingsData.endereco || '',
    cnpj: settingsData.cnpj || '',
    phone: settingsData.phone || settingsData.tel || '',
    email: settingsData.email || '',
    taxa: settingsData.taxa || '10,00',
    rodape: settingsData.rodape || ''
  };

  const { data, error } = await supabase.from('vortex_store_settings').upsert([record], { onConflict: 'store_id,id' });
  if (error) console.error('Erro ao salvar configurações no Supabase:', error);
  else localStorage.setItem('vortex_store_settings_store_id', String(storeId));
  return { data, error };
}

async function dbFetchStoreSettings() {
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  const cacheStoreId = localStorage.getItem('vortex_store_settings_store_id');
  if (!storeId) {
    try {
      const oldSettings = localStorage.getItem('vortex_store_settings');
      const oldLogo = localStorage.getItem('vortex_store_logo');
      if (oldSettings) localStorage.setItem('vortex_store_settings_archive_' + (cacheStoreId || 'unscoped'), oldSettings);
      if (oldLogo) localStorage.setItem('vortex_store_logo_archive_' + (cacheStoreId || 'unscoped'), oldLogo);
      localStorage.removeItem('vortex_store_settings');
      localStorage.removeItem('vortex_store_logo');
      localStorage.removeItem('vortex_store_settings_store_id');
    } catch (storageError) {}
    return null;
  }
  if (cacheStoreId && cacheStoreId !== String(storeId)) {
    try {
      const oldSettings = localStorage.getItem('vortex_store_settings');
      const oldLogo = localStorage.getItem('vortex_store_logo');
      if (oldSettings) localStorage.setItem('vortex_store_settings_archive_' + cacheStoreId, oldSettings);
      if (oldLogo) localStorage.setItem('vortex_store_logo_archive_' + cacheStoreId, oldLogo);
      localStorage.removeItem('vortex_store_settings');
      localStorage.removeItem('vortex_store_logo');
    } catch (storageError) {}
  }
  if (!supabase) return null;
  const { data, error } = await supabase.rpc('rpc_get_store_operational_settings');
  if (error) {
    if (cacheStoreId === String(storeId)) {
      try { return JSON.parse(localStorage.getItem('vortex_store_settings') || 'null'); } catch (storageError) {}
    }
    return null;
  }
  localStorage.setItem('vortex_store_settings_store_id', String(storeId));
  return data || null;
}

// Valida o vínculo ativo da conta e a mesma função de acesso usada pelas políticas RLS.
async function vortexResolveStoreIdForWrite() {
  const supabase = getSupabase();
  if (!supabase) return { storeId: null, error: new Error('Supabase não inicializado.') };

  // A fonte de verdade é a sessão autenticada + vínculo ativo retornado pelo banco.
  // A política RLS continua sendo a autoridade final para permitir cada gravação.
  const { data: userData, error: userError } = await supabase.auth.getUser();
  if (userError) return { storeId: null, error: userError };
  if (!userData || !userData.user) {
    return { storeId: null, error: new Error('Sessão autenticada não encontrada. Entre novamente.') };
  }

  const { data: membership, error: membershipError } = await supabase
    .from('vortex_store_members')
    .select('store_id, role')
    .eq('user_id', userData.user.id)
    .eq('status', 'active')
    .maybeSingle();

  if (membershipError) return { storeId: null, error: membershipError };
  if (!membership || !membership.store_id) {
    return { storeId: null, error: new Error('Nenhum vínculo ativo com estabelecimento foi encontrado para esta conta.') };
  }

  const storeId = String(membership.store_id);
  window.VORTEX_ACTIVE_STORE_ID = storeId;
  window.VORTEX_ACTIVE_USER_ID = userData.user.id;
  try { localStorage.setItem('vortex_active_store_id', storeId); } catch (storageError) {}
  if (window.VortexStoreStorage) window.VortexStoreStorage.setStoreId(storeId, userData.user.id, membership.role);

  return { storeId, error: null };
}

// Solicita ao banco o próximo número amigável, com contador atômico por loja/dia.
// Enquanto a migração correspondente não for aplicada, os módulos usam seu fallback local.
async function dbGetNextOrderDisplayNumber(origin) {
  const supabase = getSupabase();
  if (!supabase) return { displayId: null, error: new Error('Supabase não inicializado.') };
  const resolved = await vortexResolveStoreIdForWrite();
  if (resolved.error || !resolved.storeId) {
    return { displayId: null, error: resolved.error || new Error('Estabelecimento ativo não identificado.') };
  }
  const { data, error } = await supabase.rpc('rpc_next_order_display_number', {
    p_store_id: resolved.storeId,
    p_origin: String(origin || 'pdv')
  });
  if (error) return { displayId: null, error };
  const displayId = data && data.success === true ? data.display_id : null;
  return displayId != null && String(displayId).trim()
    ? { displayId: String(displayId), error: null }
    : { displayId: null, error: new Error('O servidor não retornou um número de pedido válido.') };
}

// Captura o custo unitário no momento da venda para que alterações futuras
// no catálogo não reescrevam artificialmente o lucro de vendas antigas.
async function dbEnrichSaleItemsWithCosts(items) {
  const sourceItems = Array.isArray(items) ? items : [];
  let recipes = [];
  let products = [];
  try {
    const [recipeData, catalogData] = await Promise.all([dbFetchRecipes(), dbFetchCatalog()]);
    recipes = Array.isArray(recipeData) ? recipeData : [];
    products = catalogData && Array.isArray(catalogData.products) ? catalogData.products : [];
  } catch (error) {
    console.warn('Não foi possível consultar custos para registrar a venda:', error);
  }

  const parseCost = value => {
    if (typeof value === 'number') return Number.isFinite(value) && value > 0 ? value : null;
    if (value == null || value === '') return null;
    let normalized = String(value).trim().replace(/[^0-9,.-]/g, '');
    if (normalized.includes(',')) normalized = normalized.replace(/\\./g, '').replace(',', '.');
    const parsed = Number(normalized);
    return Number.isFinite(parsed) && parsed > 0 ? parsed : null;
  };
  const normalizeName = value => String(value || '').trim().toLowerCase();

  return sourceItems.map(item => {
    const productId = String(item.productId || item.product_id || item.id || '');
    const name = normalizeName(item.name || item.title);
    const existingCost = parseCost(item.unitCost ?? item.costAtSale ?? item.cost_at_sale);
    const recipe = recipes.find(r => productId && String(r.productId || r.product_id || '') === productId)
      || recipes.find(r => name && normalizeName(r.productName || r.name) === name);
    const product = products.find(p => productId && String(p.id) === productId)
      || products.find(p => name && normalizeName(p.name) === name);
    const recipeCost = recipe ? parseCost(recipe.totalCost ?? recipe.cost ?? recipe.unitCost) : null;
    const productCost = product ? parseCost(product.cost ?? product.costPrice ?? product.custo ?? product.unitCost ?? product.totalCost) : null;
    const unitCost = existingCost ?? recipeCost ?? productCost;
    const enriched = { ...item };
    if (productId) enriched.productId = productId;
    if (unitCost != null) {
      enriched.unitCost = unitCost;
      enriched.costAtSale = unitCost;
      enriched.costSource = existingCost != null ? 'existing_snapshot' : recipeCost != null ? 'technical_sheet' : 'catalog';
    }
    return enriched;
  });
}

// Vendas
async function dbSaveSale(saleData) {
  const saleItemsSource = saleData.itemsAlreadyEnriched === true
    ? (Array.isArray(saleData.items) ? saleData.items : [])
    : await dbEnrichSaleItemsWithCosts(saleData.items);
  const enrichedSaleItems = saleItemsSource.map((item,index) => ({ ...item, itemId: item.itemId || item.item_id || (String(saleData.id) + '_item_' + (index + 1)) }));
  const supabase = getSupabase();
  if (!supabase) return { error: 'Supabase não inicializado', items: enrichedSaleItems };
  const resolvedStore = await vortexResolveStoreIdForWrite();
  if (resolvedStore.error || !resolvedStore.storeId) return { error: resolvedStore.error || new Error('Estabelecimento ativo não identificado.') };
  const storeId = resolvedStore.storeId;

  const record = {
    store_id: storeId,
    id: String(saleData.id),
    display_id: saleData.displayId ?? saleData.display_id ?? null,
    client: saleData.client || 'Cliente Balcão',
    channel: saleData.channel || 'pdv',
    total: parseFloat(saleData.total) || 0,
    subtotal: parseFloat(saleData.subtotal) || 0,
    discount: parseFloat(saleData.discount) || 0,
    delivery_fee: Number(saleData.deliveryFee ?? saleData.delivery_fee ?? 0) || 0,
    delivery_discount: Number(saleData.deliveryDiscount ?? saleData.delivery_discount ?? 0) || 0,
    courier_due: saleData.courierDue ?? saleData.courier_due ?? null,
    coupon_code: saleData.couponCode ?? saleData.coupon_code ?? null,
    coupon_type: saleData.couponType ?? saleData.coupon_type ?? null,
    promotion_id: saleData.promotionId ?? saleData.promotion_id ?? null,
    promotion_name: saleData.promotionName ?? saleData.promotion_name ?? null,
    pay_method: saleData.payMethod || saleData.pay_method || saleData.paymentMethod || 'PIX',
    status: saleData.status || 'completed',
    financial_status: saleData.financialStatus || saleData.financial_status || 'paid',
    date: saleData.date || new Date().toISOString().split('T')[0],
    time: saleData.time || new Date().toLocaleTimeString('pt-BR', { hour: '2-digit', minute: '2-digit' }),
    items: enrichedSaleItems,
    updated_at: new Date().toISOString()
  };

  const { data, error } = await supabase.rpc('rpc_create_sale', { p_store_id: storeId, p_sale: record });
  if (error) console.error('Erro ao salvar venda:', error);

  try {
    let localHistory = JSON.parse(localStorage.getItem('vortex_sales_history')) || [];
    localHistory = vortexScopeLocalRows('vortex_sales_history', localHistory, storeId);
    const idx = localHistory.findIndex(s => String(s.id) === String(record.id) && String(s.store_id || '') === String(storeId));
    if (idx >= 0) {
      // Reenvio idempotente confirma a existência, mas não pode reverter
      // status/itens que já mudaram no KDS ou no histórico financeiro.
      localHistory[idx] = { ...localHistory[idx], store_id: storeId, cloudSyncPending: !!error };
    } else {
      localHistory.unshift({ ...record, cloudSyncPending: !!error });
    }
    localStorage.setItem('vortex_sales_history', JSON.stringify(localHistory));
  } catch(e) {}

  return { data, error, items: record.items };
}

// Grava venda e KDS do PDV em uma única transação no PostgreSQL.
async function dbSavePdvOrderAtomic(saleData, orderData, options = {}) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Supabase não inicializado.') };

  const resolved = await vortexResolveStoreIdForWrite();
  if (resolved.error || !resolved.storeId) {
    return { data: null, error: resolved.error || new Error('Estabelecimento ativo não identificado.') };
  }

  const orderId = String(saleData.id || '');
  if (!orderId || orderId !== String(orderData.id || '')) {
    return { data: null, error: new Error('Venda e pedido precisam ter o mesmo identificador.') };
  }

  const sourceItems = saleData.itemsAlreadyEnriched === true
    ? (Array.isArray(saleData.items) ? saleData.items : [])
    : await dbEnrichSaleItemsWithCosts(saleData.items);
  const saleItems = sourceItems.map((item,index) => ({
    ...item,
    itemId: item.itemId || item.item_id || (orderId + '_item_' + (index + 1))
  }));
  const kdsSourceItems = Array.isArray(orderData.items) ? orderData.items : [];
  const kdsItems = kdsSourceItems.map((item,index) => ({
    ...item,
    itemId: saleItems[index]?.itemId || item.itemId || item.item_id || (orderId + '_item_' + (index + 1))
  }));

  const paymentMethod = saleData.payMethod || saleData.pay_method || saleData.paymentMethod ||
    orderData.payment || orderData.payMethod || 'PIX';
  const saleRecord = {
    store_id: resolved.storeId,
    id: orderId,
    display_id: saleData.displayId ?? saleData.display_id ?? orderData.displayId ?? null,
    client: saleData.client || 'Cliente Balcão',
    channel: saleData.channel || 'pdv',
    total: Number(saleData.total) || 0,
    subtotal: Number(saleData.subtotal) || 0,
    discount: Number(saleData.discount) || 0,
    delivery_fee: Number(saleData.deliveryFee ?? saleData.delivery_fee ?? 0) || 0,
    delivery_discount: Number(saleData.deliveryDiscount ?? saleData.delivery_discount ?? 0) || 0,
    courier_due: saleData.courierDue ?? saleData.courier_due ?? null,
    coupon_code: saleData.couponCode ?? saleData.coupon_code ?? null,
    coupon_type: saleData.couponType ?? saleData.coupon_type ?? null,
    promotion_id: saleData.promotionId ?? saleData.promotion_id ?? null,
    promotion_name: saleData.promotionName ?? saleData.promotion_name ?? null,
    pay_method: paymentMethod,
    paymethod: paymentMethod,
    status: saleData.status || 'completed',
    financial_status: saleData.financialStatus || saleData.financial_status || 'paid',
    date: saleData.date || new Date().toISOString().split('T')[0],
    time: saleData.time || new Date().toLocaleTimeString('pt-BR', { hour: '2-digit', minute: '2-digit' }),
    items: saleItems,
    updated_at: new Date().toISOString()
  };
  const kdsRecord = {
    store_id: resolved.storeId,
    id: orderId,
    displayId: orderData.displayId || orderData.displayid || saleRecord.display_id,
    origin: orderData.origin || saleRecord.channel || 'Balcão',
    client: orderData.client || saleRecord.client,
    address: orderData.address || '',
    payment: paymentMethod,
    paymethod: paymentMethod,
    pay_method: paymentMethod,
    cashgiven: Number(orderData.cashGiven ?? orderData.cashgiven ?? 0) || 0,
    change: Number(orderData.change ?? orderData.changeValue ?? 0) || 0,
    time: orderData.time || saleRecord.time,
    date: orderData.date || saleRecord.date,
    items: kdsItems,
    total: Number(orderData.total ?? saleRecord.total) || 0,
    subtotal: Number(orderData.subtotal ?? saleRecord.subtotal) || 0,
    discount: Number(orderData.discount ?? saleRecord.discount) || 0,
    delivery_fee: Number(orderData.deliveryFee ?? orderData.delivery_fee ?? saleRecord.delivery_fee) || 0,
    delivery_discount: Number(orderData.deliveryDiscount ?? orderData.delivery_discount ?? saleRecord.delivery_discount) || 0,
    courier_due: orderData.courierDue ?? orderData.courier_due ?? saleRecord.courier_due,
    coupon_code: orderData.couponCode ?? orderData.coupon_code ?? saleRecord.coupon_code,
    coupon_type: orderData.couponType ?? orderData.coupon_type ?? saleRecord.coupon_type,
    observation: orderData.observation || '',
    status: orderData.status || 'new',
    code: orderData.code || String(orderData.displayId || orderId),
    updated_at: new Date().toISOString()
  };

  const markPending = (key, record, pending = true) => {
    try {
      let rows = JSON.parse(localStorage.getItem(key) || '[]');
      rows = vortexScopeLocalRows(key, rows, resolved.storeId);
      const index = rows.findIndex(row => String(row.id) === orderId && String(row.store_id || '') === String(resolved.storeId));
      if (index >= 0) rows[index] = { ...rows[index], store_id: resolved.storeId, cloudSyncPending: !!pending };
      else rows.unshift({ ...record, cloudSyncPending: !!pending });
      localStorage.setItem(key, JSON.stringify(rows));
    } catch (error) {}
  };

  const { data, error } = await supabase.rpc('rpc_create_pdv_order_atomic', {
    p_store_id: resolved.storeId,
    p_sale: saleRecord,
    p_order: kdsRecord
  });

  if (error) {
    markPending('vortex_sales_history', saleRecord);
    markPending('vortex_kds_orders', kdsRecord);
    console.error('Falha na gravação transacional do PDV/KDS:', error);
    return { data, error, items: saleItems };
  }

  // A RPC confirmou o commit dos dois registros; limpa a pendência local
  // antes de atualizar os caches com a versão remota mais recente.
  markPending('vortex_sales_history', saleRecord, false);
  markPending('vortex_kds_orders', kdsRecord, false);
  if (!options.skipRefresh) {
    await Promise.all([
      dbFetchSales(),
      dbFetchKdsOrders()
    ]);
  }

  return { data, error: null, items: saleItems };
}

// Fecha comanda: venda, pedidos KDS e remoção do carrinho são atômicos no banco.
async function dbCloseTableAtomic(saleData, tableNumber, orderIds, paymentMethod, cashGiven, changeValue) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Supabase não inicializado.') };
  const resolved = await vortexResolveStoreIdForWrite();
  if (resolved.error || !resolved.storeId) {
    return { data: null, error: resolved.error || new Error('Estabelecimento ativo não identificado.') };
  }
  if (!Array.isArray(orderIds) || !orderIds.length) {
    return { data: null, error: new Error('Nenhum pedido KDS vinculado à comanda.') };
  }

  const sourceItems = saleData.itemsAlreadyEnriched === true
    ? (Array.isArray(saleData.items) ? saleData.items : [])
    : await dbEnrichSaleItemsWithCosts(saleData.items);
  const saleItems = sourceItems.map((item,index) => ({
    ...item,
    itemId: item.itemId || item.item_id || (String(saleData.id) + '_item_' + (index + 1))
  }));
  const method = String(paymentMethod || saleData.pay_method || saleData.payMethod || 'PIX');
  const isCash = method.toLowerCase() === 'dinheiro';
  const saleRecord = {
    store_id: resolved.storeId,
    id: String(saleData.id),
    display_id: saleData.displayId ?? saleData.display_id ?? null,
    date: saleData.date || new Date().toISOString().split('T')[0],
    time: saleData.time || new Date().toLocaleTimeString('pt-BR', { hour: '2-digit', minute: '2-digit' }),
    channel: saleData.channel || ('Mesa ' + String(tableNumber)),
    client: saleData.client || ('Mesa ' + String(tableNumber)),
    items: saleItems,
    subtotal: Number(saleData.subtotal) || 0,
    discount: Number(saleData.discount) || 0,
    delivery_fee: Number(saleData.deliveryFee ?? saleData.delivery_fee ?? 0) || 0,
    delivery_discount: Number(saleData.deliveryDiscount ?? saleData.delivery_discount ?? 0) || 0,
    courier_due: saleData.courierDue ?? saleData.courier_due ?? null,
    coupon_code: saleData.couponCode ?? saleData.coupon_code ?? null,
    coupon_type: saleData.couponType ?? saleData.coupon_type ?? null,
    promotion_id: saleData.promotionId ?? saleData.promotion_id ?? null,
    promotion_name: saleData.promotionName ?? saleData.promotion_name ?? null,
    total: Number(saleData.total) || 0,
    pay_method: method,
    paymethod: method,
    status: saleData.status || 'finished',
    financial_status: saleData.financialStatus || saleData.financial_status || 'paid',
    customer_phone: saleData.customerPhone ?? saleData.customer_phone ?? null,
    updated_at: new Date().toISOString()
  };

  const { data, error } = await supabase.rpc('rpc_close_table_atomic', {
    p_store_id: resolved.storeId,
    p_table_number: Number(tableNumber),
    p_sale: saleRecord,
    p_order_ids: orderIds.map(id => String(id)),
    p_payment_method: method,
    p_cashgiven: isCash ? (Number(cashGiven) || 0) : 0,
    p_change: isCash ? (Number(changeValue) || 0) : 0
  });
  if (error) return { data, error, items: saleItems };

  // A confirmação do servidor libera os caches locais; não altera os dados
  // financeiros se o mesmo fechamento estiver sendo repetido.
  try {
    const history = JSON.parse(localStorage.getItem('vortex_sales_history') || '[]');
    const historyScoped = vortexScopeLocalRows('vortex_sales_history', history, resolved.storeId);
    const saleIndex = historyScoped.findIndex(row => String(row.id) === String(saleRecord.id) && String(row.store_id || '') === String(resolved.storeId));
    if (saleIndex >= 0) historyScoped[saleIndex] = { ...historyScoped[saleIndex], store_id: resolved.storeId, cloudSyncPending: false };
    else historyScoped.unshift({ ...saleRecord, cloudSyncPending: false });
    localStorage.setItem('vortex_sales_history', JSON.stringify(historyScoped));
  } catch (storageError) {}

  try {
    const ordersRaw = JSON.parse(localStorage.getItem('vortex_kds_orders') || '[]');
    const orders = vortexScopeLocalRows('vortex_kds_orders', ordersRaw, resolved.storeId);
    const ids = new Set(orderIds.map(id => String(id)));
    orders.forEach(order => {
      if (ids.has(String(order.id)) && String(order.store_id || '') === String(resolved.storeId) && /^Mesa\s/i.test(String(order.origin || '')) && order.status !== 'cancelled') {
        order.status = 'finished';
        order.payment = method;
        order.payMethod = method;
        order.paymethod = method;
        order.pay_method = method;
        order.cashgiven = isCash ? (Number(cashGiven) || 0) : 0;
        order.cashGiven = order.cashgiven;
        order.change = isCash ? (Number(changeValue) || 0) : 0;
        order.changeValue = order.change;
        order.cloudSyncPending = false;
      }
    });
    localStorage.setItem('vortex_kds_orders', JSON.stringify(orders));
  } catch (storageError) {}

  const [cloudStock, cloudMovements] = await Promise.all([
    typeof dbFetchStock === 'function' ? dbFetchStock() : Promise.resolve(null),
    typeof dbFetchStockMovements === 'function' ? dbFetchStockMovements() : Promise.resolve(null)
  ]);
  if (Array.isArray(cloudStock)) localStorage.setItem('vortex_stock_items', JSON.stringify(cloudStock));
  if (Array.isArray(cloudMovements)) localStorage.setItem('vortex_stock_movements', JSON.stringify(cloudMovements));
  await Promise.all([dbFetchSales(), dbFetchKdsOrders()]);
  return { data, error: null, items: saleItems };
}

function vortexMarkFetchArraySource(items, cloudConfirmed) {
  const safeItems = Array.isArray(items) ? items : [];
  try { Object.defineProperty(safeItems, 'cloudConfirmed', { value: !!cloudConfirmed, configurable: true }); } catch (error) {}
  return safeItems;
}

// Mantém caches locais separados por tenant. Registros pendentes sem store_id
// são arquivados para revisão, nunca reenviados à loja atualmente selecionada.
function vortexScopeLocalRows(cacheKey, rows, storeId) {
  const currentStoreId = String(storeId || '');
  const safeRows = Array.isArray(rows) ? rows : [];
  const scoped = [];
  const quarantine = safeRows.filter(row =>
    row && row.cloudSyncPending === true &&
    String(row.store_id || row.storeId || '') !== currentStoreId
  );
  if (quarantine.length) {
    try {
      const archiveKey = cacheKey + '_pending_archive';
      const archive = JSON.parse(localStorage.getItem(archiveKey) || '[]');
      const merged = new Map((Array.isArray(archive) ? archive : []).map(row =>
        [String(row.store_id || row.storeId || 'unknown') + ':' + String(row.id), row]
      ));
      quarantine.forEach(row =>
        merged.set(String(row.store_id || row.storeId || 'unknown') + ':' + String(row.id), row)
      );
      localStorage.setItem(archiveKey, JSON.stringify(Array.from(merged.values())));
      console.warn('Registros pendentes de outro tenant foram arquivados e não serão reenviados:', cacheKey, quarantine.length);
    } catch (error) {}
  }
  safeRows.forEach(row => {
    if (row && String(row.store_id || row.storeId || '') === currentStoreId) scoped.push(row);
  });
  return scoped;
}

async function dbFetchSales() {
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) {
    try { localStorage.setItem('vortex_sales_history','[]'); localStorage.removeItem('vortex_sales_history_store_id'); } catch (storageError) {}
    return vortexMarkFetchArraySource([], false);
  }
  if (!supabase) {
    let cached = [];
    try { cached = JSON.parse(localStorage.getItem('vortex_sales_history') || '[]'); } catch (error) {}
    const scoped = vortexScopeLocalRows('vortex_sales_history', cached, storeId);
    localStorage.setItem('vortex_sales_history', JSON.stringify(scoped));
    return vortexMarkFetchArraySource(scoped, false);
  }

  const { data, error } = await supabase.from('vortex_sales_history').select('*').eq('store_id', storeId);
  if (error) return vortexMarkFetchArraySource(JSON.parse(localStorage.getItem('vortex_sales_history')) || [], false);
  if (!data) return vortexMarkFetchArraySource([], true);

  const mapped = data.map(item => ({
    store_id: storeId,
    id: item.id,
    displayId: (() => { const candidate = item.display_id || item.displayId || item.code || null; if (candidate && !/^(pdv_|deliv_|mesa_)/i.test(String(candidate))) return candidate; return /^(pdv_|deliv_|mesa_)/i.test(String(item.id || '')) ? null : item.id; })(),
    client: item.client,
    channel: item.channel,
    total: parseFloat(item.total) || 0,
    subtotal: parseFloat(item.subtotal) || 0,
    discount: parseFloat(item.discount) || 0,
    deliveryFee: Number(item.delivery_fee ?? 0) || 0,
    deliveryDiscount: Number(item.delivery_discount ?? 0) || 0,
    courierDue: item.courier_due == null ? null : Number(item.courier_due) || 0,
    couponCode: item.coupon_code || null,
    couponType: item.coupon_type || null,
    promotionId: item.promotion_id || null,
    promotionName: item.promotion_name || null,
    payMethod: item.payMethod || item.pay_method || 'Pix',
    status: item.status || 'completed',
    financialStatus: item.financial_status || 'paid',
    cancellationReason: item.cancellation_reason || '',
    cancelledAt: item.cancelled_at || null,
    date: item.date,
    time: item.time,
    items: item.items || []
  }));

  let localPending = [];
  try {
    const cached = JSON.parse(localStorage.getItem('vortex_sales_history')) || [];
    const scopedCached = vortexScopeLocalRows('vortex_sales_history', cached, storeId);
    localPending = scopedCached.filter(sale => sale && sale.cloudSyncPending === true);
  } catch(e) {}
  const mergedSales = new Map(mapped.map(sale => [String(sale.id), sale]));
  // A nuvem vence quando já existe o mesmo ID: uma resposta perdida pode ter
  // deixado o cache marcado como pendente mesmo depois do commit no servidor.
  localPending.forEach(sale => {
    if (!mergedSales.has(String(sale.id))) mergedSales.set(String(sale.id), sale);
  });
  const finalSales = vortexMarkFetchArraySource(Array.from(mergedSales.values()), true);
  try { localStorage.setItem('vortex_sales_history', JSON.stringify(finalSales)); } catch(e) {}
  return finalSales;
}

// KDS Orders
async function dbSaveKdsOrder(orderData) {
  const supabase = getSupabase();
  if (!supabase) return { error: 'Supabase não inicializado' };
  const resolvedStore = await vortexResolveStoreIdForWrite();
  if (resolvedStore.error || !resolvedStore.storeId) return { error: resolvedStore.error || new Error('Estabelecimento ativo não identificado.') };
  const storeId = resolvedStore.storeId;

  const record = {
    store_id: storeId,
    id: String(orderData.id),
    origin: orderData.origin || 'Balcão',
    client: orderData.client || 'Cliente Balcão',
    address: orderData.address || '',
    payment: orderData.payment || orderData.payMethod || 'Dinheiro',
    paymethod: orderData.payment || orderData.payMethod || orderData.paymethod || orderData.pay_method || 'Dinheiro',
    pay_method: orderData.payment || orderData.payMethod || orderData.pay_method || orderData.paymethod || 'Dinheiro',
    cashgiven: parseFloat(orderData.cashGiven || orderData.cashgiven || 0),
    change: parseFloat(orderData.change || 0),
    time: orderData.time || new Date().toLocaleTimeString('pt-BR', { hour: '2-digit', minute: '2-digit' }),
    date: orderData.date || new Date().toISOString().split('T')[0],
    dateformatted: orderData.dateFormatted || orderData.dateformatted || new Date().toLocaleDateString('pt-BR'),
    items: Array.isArray(orderData.items) ? orderData.items.map((item,index) => ({ ...item, itemId: item.itemId || item.item_id || (String(orderData.id) + '_item_' + (index + 1)) })) : [],
    total: parseFloat(orderData.total) || 0,
    subtotal: Number(orderData.subtotal ?? orderData.subtotal) || 0,
    discount: Number(orderData.discount) || 0,
    delivery_fee: Number(orderData.deliveryFee ?? orderData.delivery_fee ?? 0) || 0,
    delivery_discount: Number(orderData.deliveryDiscount ?? orderData.delivery_discount ?? 0) || 0,
    courier_due: orderData.courierDue ?? orderData.courier_due ?? null,
    coupon_code: orderData.couponCode ?? orderData.coupon_code ?? null,
    coupon_type: orderData.couponType ?? orderData.coupon_type ?? null,
    observation: orderData.observation || '',
    status: orderData.status || 'received',
    financial_status: orderData.financialStatus || 'paid',
    code: orderData.code || '',
    displayId: orderData.displayId || orderData.displayid || null,
    updated_at: new Date().toISOString()
  };

  const { data, error } = await supabase.rpc('rpc_create_kds_order', { p_store_id: storeId, p_order: record });
  if (error) console.error('Erro ao salvar KDS:', error);

  try {
    let localKds = JSON.parse(localStorage.getItem('vortex_kds_orders')) || [];
    const idx = localKds.findIndex(o => String(o.id) === String(record.id));
    if (idx >= 0) localKds[idx] = { ...localKds[idx], cloudSyncPending: !!error };
    else localKds.unshift({ ...record, cloudSyncPending: !!error });
    localStorage.setItem('vortex_kds_orders', JSON.stringify(localKds));
  } catch(e) {}

  return { data, error };
}

// Grava pedidos KDS com as colunas mínimas já utilizadas por PDV e Mesas.
async function dbSaveKdsOrderMinimal(orderData) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Supabase não inicializado.') };
  const resolved = await vortexResolveStoreIdForWrite();
  if (resolved.error || !resolved.storeId) return { data: null, error: resolved.error || new Error('Estabelecimento ativo não identificado.') };
  const record = {
    store_id: resolved.storeId, id: String(orderData.id), displayId: orderData.displayId || orderData.displayid || null, origin: orderData.origin || 'Balcão',
    client: orderData.client || 'Cliente Balcão', address: orderData.address || '',
    payment: orderData.payment || orderData.payMethod || orderData.paymethod || orderData.pay_method || 'Dinheiro',
    paymethod: orderData.payment || orderData.payMethod || orderData.paymethod || orderData.pay_method || 'Dinheiro',
    pay_method: orderData.payment || orderData.payMethod || orderData.pay_method || orderData.paymethod || 'Dinheiro',
    cashgiven: Number(orderData.cashGiven ?? orderData.cashgiven ?? 0) || 0,
    change: Number(orderData.change ?? orderData.changeValue ?? 0) || 0,
    time: orderData.time || '',
    date: orderData.date || new Date().toISOString().slice(0, 10),
    dateformatted: orderData.dateFormatted || orderData.dateformatted || '',
    items: Array.isArray(orderData.items) ? orderData.items.map((item,index) => ({ ...item, itemId: item.itemId || item.item_id || (String(orderData.id) + '_item_' + (index + 1)) })) : [], total: Number(orderData.total) || 0,
    subtotal: Number(orderData.subtotal) || 0, discount: Number(orderData.discount) || 0,
    delivery_fee: Number(orderData.deliveryFee ?? orderData.delivery_fee ?? 0) || 0,
    delivery_discount: Number(orderData.deliveryDiscount ?? orderData.delivery_discount ?? 0) || 0,
    courier_due: orderData.courierDue ?? orderData.courier_due ?? null,
    coupon_code: orderData.couponCode ?? orderData.coupon_code ?? null,
    coupon_type: orderData.couponType ?? orderData.coupon_type ?? null,
    observation: orderData.observation || '', status: orderData.status || 'new', code: orderData.code || String(orderData.displayId || orderData.displayid || orderData.id)
  };
  const { data, error } = await supabase.rpc('rpc_create_kds_order', { p_store_id: resolved.storeId, p_order: record });
  try {
    let localOrders = JSON.parse(localStorage.getItem('vortex_kds_orders')) || [];
    localOrders = vortexScopeLocalRows('vortex_kds_orders', localOrders, resolved.storeId);
    const index = localOrders.findIndex(order => String(order.id) === String(record.id) && String(order.store_id || '') === String(resolved.storeId));
    if (index >= 0) localOrders[index] = { ...localOrders[index], store_id: resolved.storeId, cloudSyncPending: !!error };
    else localOrders.unshift({ ...record, cloudSyncPending: !!error });
    localStorage.setItem('vortex_kds_orders', JSON.stringify(localOrders));
  } catch(e) {}
  return { data, error };
}

let vortexPendingOrderSyncPromise = null;

// Reconcilia gravações cujo navegador perdeu a resposta. Os RPCs de criação
// são idempotentes; a nuvem é consultada antes e depois para não sobrescrever
// alterações mais recentes de status/itens com o payload inicial em cache.
async function dbRetryPendingOrderSync() {
  if (vortexPendingOrderSyncPromise) return await vortexPendingOrderSyncPromise;
  vortexPendingOrderSyncPromise = (async () => {
    const supabase = getSupabase();
    const storeId = await vortexGetCurrentStoreId();
    if (!supabase || !storeId) return { attempted: 0, synced: 0, failed: 0, skipped: true };

    try {
      await Promise.all([
        typeof dbFetchSales === 'function' ? dbFetchSales() : Promise.resolve([]),
        typeof dbFetchKdsOrders === 'function' ? dbFetchKdsOrders() : Promise.resolve([])
      ]);
    } catch (error) {
      console.warn('Não foi possível reconciliar o cache antes da tentativa de sincronização.', error);
    }

    let sales = [], orders = [];
    try { sales = JSON.parse(localStorage.getItem('vortex_sales_history') || '[]'); } catch (error) {}
    try { orders = JSON.parse(localStorage.getItem('vortex_kds_orders') || '[]'); } catch (error) {}
    const allSales = vortexScopeLocalRows('vortex_sales_history', Array.isArray(sales) ? sales : [], storeId);
    const allOrders = vortexScopeLocalRows('vortex_kds_orders', Array.isArray(orders) ? orders : [], storeId);
    const pendingSales = allSales.filter(row => row && row.id && row.cloudSyncPending === true && String(row.store_id || '') === String(storeId));
    const pendingOrders = allOrders.filter(row => row && row.id && row.cloudSyncPending === true && String(row.store_id || '') === String(storeId));
    const pendingIds = new Set([
      ...pendingSales.map(row => String(row.id)),
      ...pendingOrders.map(row => String(row.id))
    ]);
    const tasks = [];
    for (const id of pendingIds) {
      const sale = allSales.find(row => String(row.id) === id);
      const order = allOrders.find(row => String(row.id) === id);
      const origin = String(order?.origin || '').toLowerCase();
      const channel = String(sale?.channel || '').toLowerCase();
      // Delivery usa RPCs próprias que validam orçamento/quote; nunca tentar
      // recriar pedido de entrega pela RPC genérica do KDS.
      if (origin.includes('delivery') || channel.includes('delivery')) {
        console.warn('Pedido de delivery pendente exige reconciliação pela rotina de quote específica:', id);
        continue;
      }
      const isPdvPair = sale && order &&
        !origin.includes('mesa') && !channel.includes('mesa') &&
        ['new','received'].includes(String(order.status || 'new').toLowerCase());
      if (isPdvPair) {
        tasks.push(dbSavePdvOrderAtomic(
          { ...sale, itemsAlreadyEnriched: false },
          order,
          { skipRefresh: true }
        ));
      } else {
        if (sale && sale.cloudSyncPending === true) {
          tasks.push(dbSaveSale({ ...sale, itemsAlreadyEnriched: false }));
        }
        if (order && order.cloudSyncPending === true) {
          tasks.push(dbSaveKdsOrderMinimal(order));
        }
      }
    }
    if (!tasks.length) return { attempted: 0, synced: 0, failed: 0 };

    const results = await Promise.all(tasks.map(task => Promise.resolve(task).catch(error => ({ error }))));
    const failed = results.filter(result => !result || result.error).length;
    const synced = results.length - failed;

    // Atualiza caches com a versão confirmada do banco após os reenvios.
    try {
      await Promise.all([
        typeof dbFetchSales === 'function' ? dbFetchSales() : Promise.resolve([]),
        typeof dbFetchKdsOrders === 'function' ? dbFetchKdsOrders() : Promise.resolve([])
      ]);
    } catch (error) {
      console.warn('A gravação foi tentada, mas a atualização final do cache ficou pendente.', error);
    }

    if (failed) console.warn('Ainda existem registros aguardando sincronização com o Supabase.', { attempted: results.length, synced, failed });
    else console.info('Registros locais pendentes sincronizados com o Supabase.', { attempted: results.length, synced });
    return { attempted: results.length, synced, failed };
  })();

  try {
    return await vortexPendingOrderSyncPromise;
  } catch (error) {
    console.warn('A rotina de recuperação de sincronização não foi concluída:', error);
    return { attempted: 0, synced: 0, failed: 1, error };
  } finally {
    vortexPendingOrderSyncPromise = null;
  }
}

if (typeof window !== 'undefined' && window.addEventListener) {
  window.addEventListener('online', () => {
    dbRetryPendingOrderSync()
      .then(() => dbRetryPendingStockConsumption())
      .catch(error => console.warn('Falha ao retomar sincronização pendente:', error));
  });
}

async function dbUpdateKdsOrder(orderId, updates) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Supabase não inicializado.') };
  const resolved = await vortexResolveStoreIdForWrite();
  if (resolved.error || !resolved.storeId) return { data: null, error: resolved.error || new Error('Estabelecimento ativo não identificado.') };
  const safeUpdates = { ...(updates || {}) };
  delete safeUpdates.id; delete safeUpdates.store_id;
  if (Object.keys(safeUpdates).length !== 1 || !safeUpdates.status) {
    return { data: null, error: new Error('Atualização inválida. Alterações de pedido precisam usar uma operação autorizada.') };
  }
  const { data, error } = await supabase.rpc('rpc_update_kds_order_status', {
    p_store_id: resolved.storeId,
    p_order_id: String(orderId),
    p_status: String(safeUpdates.status)
  });
  return { data, error };
}

// ============================================================
// OPERAÇÃO DE ROTAS E PAINEL DO MOTOBOY
// As mutações são sempre validadas por RPC no banco; localStorage
// não é fonte de verdade para atribuições, saídas ou entregas.
// ============================================================
async function vortexDeliveryRpc(rpcName, params) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  return await supabase.rpc(rpcName, params || {});
}

async function dbCreateDeliveryRoute(courierUserId, orderIds) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  if (!Array.isArray(orderIds) || !orderIds.length) return { data: null, error: new Error('Selecione ao menos um pedido.') };
  return await vortexDeliveryRpc('rpc_create_delivery_route', {
    p_store_id: storeId,
    p_courier_user_id: String(courierUserId || ''),
    p_order_ids: orderIds.map(id => String(id))
  });
}

async function dbConfirmDeliveryCode(orderId, code) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_confirm_delivery_code', {
    p_store_id: storeId,
    p_order_id: String(orderId || ''),
    p_code: String(code || '').replace(/\D/g, '')
  });
}

async function dbConfirmManualDelivery(orderId) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_confirm_delivery_manual_by_courier', {
    p_store_id: storeId,
    p_order_id: String(orderId || '')
  });
}

async function dbFetchMyDeliveryRoutes() {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_get_my_delivery_routes', { p_store_id: storeId });
}

async function dbStartDeliveryRoute(routeId) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_start_delivery_route', {
    p_store_id: storeId,
    p_route_id: String(routeId || '')
  });
}

async function dbReportDeliveryOccurrence(routeId, orderId, occurrenceType, notes) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_report_delivery_occurrence', {
    p_store_id: storeId,
    p_route_id: String(routeId || ''),
    p_order_id: String(orderId || ''),
    p_occurrence_type: String(occurrenceType || ''),
    p_notes: String(notes || '')
  });
}

async function dbGetDeliveryCourierPresence() {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_get_my_delivery_courier_presence', { p_store_id: storeId });
}

async function dbSetDeliveryCourierPresence(status) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_set_delivery_courier_presence', {
    p_store_id: storeId,
    p_status: String(status || '')
  });
}

async function dbGetDeliveryDispatchRoutes() {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_get_delivery_dispatch_routes', { p_store_id: storeId });
}

async function dbGetDeliveryDispatchCouriers() {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_get_delivery_dispatch_couriers', { p_store_id: storeId });
}

async function dbUpdateDeliveryRouteStops(routeId, expectedVersion, orderIds) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_update_delivery_route_stops', {
    p_store_id: storeId,
    p_route_id: String(routeId || ''),
    p_expected_version: Number(expectedVersion),
    p_order_ids: Array.isArray(orderIds) ? orderIds.map(String) : []
  });
}

async function dbSetDeliveryStopDeadline(routeId, orderId, expectedVersion, promisedAt) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_set_delivery_stop_deadline', {
    p_store_id: storeId,
    p_route_id: String(routeId || ''),
    p_order_id: String(orderId || ''),
    p_expected_version: Number(expectedVersion),
    p_promised_delivery_at: promisedAt || null
  });
}

async function dbRecalculatePendingDeliveryCourierStopPayments(routeId) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  if (!routeId) return { data: null, error: new Error('Rota não identificada.') };
  return await vortexDeliveryRpc('rpc_recalculate_pending_delivery_courier_stop_payments', {
    p_store_id: storeId,
    p_route_id: String(routeId)
  });
}

async function dbTransferDeliveryRoute(routeId, newCourierUserId) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_transfer_delivery_route', {
    p_store_id: storeId, p_route_id: String(routeId || ''),
    p_new_courier_user_id: String(newCourierUserId || '')
  });
}

async function dbResolveDeliveryOccurrence(routeId, orderId, resolution, notes) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_resolve_delivery_occurrence', {
    p_store_id: storeId, p_route_id: String(routeId || ''),
    p_order_id: String(orderId || ''), p_resolution: String(resolution || ''),
    p_notes: String(notes || '')
  });
}

async function dbCancelDeliveryRoute(routeId, reason) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_cancel_delivery_route', {
    p_store_id: storeId, p_route_id: String(routeId || ''), p_reason: String(reason || '')
  });
}

async function dbCalculateDeliveryStopDistance(routeId, orderId) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  if (!routeId || !orderId) return { data: null, error: new Error('Rota ou pedido não identificado.') };
  return await supabase.functions.invoke('calculate-delivery-distance', {
    body: { route_id: String(routeId), order_id: String(orderId) }
  });
}

async function dbCalculateDeliveryRouteDistances(routeId, orderIds) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  const ids = Array.from(new Set((Array.isArray(orderIds) ? orderIds : []).map(id => String(id || '').trim()).filter(Boolean)));
  if (!routeId || !ids.length || ids.length > 24) return { data: null, error: new Error('Informe uma rota e entre 1 e 24 entregas para calcular.') };
  return await supabase.functions.invoke('calculate-delivery-distance', {
    body: { action: 'calculate_route', route_id: String(routeId), order_ids: ids }
  });
}

async function dbResolveDeliveryRouteLocations(routeId, orderIds) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  const ids = Array.from(new Set((Array.isArray(orderIds) ? orderIds : []).map(id => String(id || '').trim()).filter(Boolean)));
  if (!routeId || !ids.length || ids.length > 24) return { data: null, error: new Error('Informe uma rota e entre 1 e 24 entregas para localizar.') };
  return await supabase.functions.invoke('calculate-delivery-distance', {
    body: { action: 'resolve_route_locations', route_id: String(routeId), order_ids: ids }
  });
}

async function dbSetDeliveryStopManualLocation(routeId, orderId, latitude, longitude) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  if (!routeId || !orderId || !Number.isFinite(Number(latitude)) || !Number.isFinite(Number(longitude))) {
    return { data: null, error: new Error('Informe a rota, o pedido e uma posição válida no mapa.') };
  }
  return await vortexDeliveryRpc('rpc_set_delivery_stop_manual_location', {
    p_store_id: storeId,
    p_route_id: String(routeId),
    p_order_id: String(orderId),
    p_latitude: Number(latitude),
    p_longitude: Number(longitude)
  });
}

async function dbOptimizeDeliveryRoute(orderIds) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  const ids = Array.from(new Set((Array.isArray(orderIds) ? orderIds : []).map(id => String(id || '').trim()).filter(Boolean)));
  if (!ids.length || ids.length > 24) return { data: null, error: new Error('Selecione entre 1 e 24 pedidos para otimizar.') };
  return await supabase.functions.invoke('calculate-delivery-distance', {
    body: { action: 'optimize', order_ids: ids }
  });
}

async function dbUpdateDeliveryPayment(orderId, paymentMethod, paymentStatus, cashGiven, change) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_update_delivery_payment', {
    p_store_id: storeId, p_order_id: String(orderId || ''),
    p_payment_method: String(paymentMethod || ''),
    p_payment_status: paymentStatus == null ? null : String(paymentStatus),
    p_cash_given: Number(cashGiven || 0), p_change: Number(change || 0)
  });
}

async function dbGetDeliveryPaymentStatuses() {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_get_delivery_payment_statuses', { p_store_id: storeId });
}

async function dbGetDeliveryHistory(startDate, endDate, ownOnly) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  const start = String(startDate || '');
  const end = String(endDate || '');
  if (!/^\d{4}-\d{2}-\d{2}$/.test(start) || !/^\d{4}-\d{2}-\d{2}$/.test(end) || start > end) {
    return { data: null, error: new Error('Selecione um período válido para consultar o histórico.') };
  }
  return await vortexDeliveryRpc(ownOnly ? 'rpc_get_my_delivery_history' : 'rpc_get_delivery_dispatch_history', {
    p_store_id: storeId, p_start_date: start, p_end_date: end
  });
}

async function dbSaveDeliveryCourierPaymentRules(config) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  const payload = config && typeof config === 'object' ? config : {};
  return await vortexDeliveryRpc('rpc_save_delivery_courier_payment_rules', {
    p_store_id: storeId,
    p_mode: String(payload.mode || 'fixed'),
    p_fixed_amount: payload.fixedAmount == null || payload.fixedAmount === '' ? null : Number(payload.fixedAmount),
    p_neighborhood_rates: Array.isArray(payload.neighborhoodRates) ? payload.neighborhoodRates : []
  });
}

async function dbGetDeliveryCourierEarnings(startDate, endDate, courierUserId) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  const start = String(startDate || ''), end = String(endDate || '');
  if (!/^\d{4}-\d{2}-\d{2}$/.test(start) || !/^\d{4}-\d{2}-\d{2}$/.test(end) || start > end) {
    return { data: null, error: new Error('Selecione um período válido para consultar os repasses.') };
  }
  return await vortexDeliveryRpc('rpc_get_delivery_courier_earnings', {
    p_store_id: storeId, p_start_date: start, p_end_date: end,
    p_courier_user_id: courierUserId || null
  });
}

async function dbRecoverPendingDeliveryCourierPayouts(startDate, endDate) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  const start = String(startDate || ''), end = String(endDate || '');
  if (!/^\d{4}-\d{2}-\d{2}$/.test(start) || !/^\d{4}-\d{2}-\d{2}$/.test(end) || start > end) {
    return { data: null, error: new Error('Selecione um período válido para recuperar as remunerações.') };
  }
  return await vortexDeliveryRpc('rpc_recover_pending_delivery_courier_payouts', {
    p_store_id: storeId, p_start_date: start, p_end_date: end
  });
}

async function dbMarkDeliveryCourierPaymentPaid(stopId, paymentMethod, paymentReference, paymentNotes) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  if (!stopId) return { data: null, error: new Error('Entrega não identificada.') };
  return await vortexDeliveryRpc('rpc_mark_delivery_courier_payment_paid', {
    p_store_id: storeId, p_stop_id: String(stopId),
    p_payment_method: String(paymentMethod || ''),
    p_payment_reference: String(paymentReference || ''),
    p_payment_notes: String(paymentNotes || '')
  });
}

async function dbRegisterDeliveryCourierCompensation(routeId, orderId, amount, notes) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  if (!routeId || !orderId) return { data: null, error: new Error('Rota ou pedido não identificado.') };
  const value = Number(amount);
  if (!Number.isFinite(value) || value < 0 || value > 10000) {
    return { data: null, error: new Error('Informe uma compensação entre R$ 0,00 e R$ 10.000,00.') };
  }
  return await vortexDeliveryRpc('rpc_register_delivery_courier_compensation', {
    p_store_id: storeId,
    p_route_id: String(routeId),
    p_order_id: String(orderId),
    p_amount: Math.round(value * 100) / 100,
    p_notes: String(notes || '')
  });
}

async function dbGetDeliveryCourierPaymentRules() {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  return await vortexDeliveryRpc('rpc_get_delivery_courier_payment_rules', { p_store_id: storeId });
}

window.VortexDelivery = {
  createRoute: dbCreateDeliveryRoute,
  fetchDispatchRoutes: dbGetDeliveryDispatchRoutes,
  fetchDispatchCouriers: dbGetDeliveryDispatchCouriers,
  transferRoute: dbTransferDeliveryRoute,
  updateRouteStops: dbUpdateDeliveryRouteStops,
  setStopDeadline: dbSetDeliveryStopDeadline,
  recalculatePendingCourierStopPayments: dbRecalculatePendingDeliveryCourierStopPayments,
  calculateStopDistance: dbCalculateDeliveryStopDistance,
  calculateRouteDistances: dbCalculateDeliveryRouteDistances,
  resolveRouteLocations: dbResolveDeliveryRouteLocations,
  setStopManualLocation: dbSetDeliveryStopManualLocation,
  optimizeRoute: dbOptimizeDeliveryRoute,
  resolveOccurrence: dbResolveDeliveryOccurrence,
  cancelRoute: dbCancelDeliveryRoute,
  fetchMyRoutes: dbFetchMyDeliveryRoutes,
  confirmDeliveryCode: dbConfirmDeliveryCode,
  confirmManualDelivery: dbConfirmManualDelivery,
  startRoute: dbStartDeliveryRoute,
  reportOccurrence: dbReportDeliveryOccurrence,
  getPresence: dbGetDeliveryCourierPresence,
  setPresence: dbSetDeliveryCourierPresence,
  fetchHistory: dbGetDeliveryHistory,
  updatePayment: dbUpdateDeliveryPayment,
  fetchPaymentStatuses: dbGetDeliveryPaymentStatuses,
  savePaymentRules: dbSaveDeliveryCourierPaymentRules,
  getPaymentRules: dbGetDeliveryCourierPaymentRules,
  fetchCourierEarnings: dbGetDeliveryCourierEarnings,
  recoverPendingCourierPayouts: dbRecoverPendingDeliveryCourierPayouts,
  markCourierPaymentPaid: dbMarkDeliveryCourierPaymentPaid,
  registerCancellationCompensation: dbRegisterDeliveryCourierCompensation,
};

async function dbFetchKdsOrders() {
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return [];
  if (!supabase) {
    let cached = [];
    try { cached = JSON.parse(localStorage.getItem('vortex_kds_orders') || '[]'); } catch (error) {}
    const scoped = vortexScopeLocalRows('vortex_kds_orders', cached, storeId);
    localStorage.setItem('vortex_kds_orders', JSON.stringify(scoped));
    return scoped;
  }

  const { data, error } = await supabase.rpc('rpc_get_kds_orders');
  if (error || !Array.isArray(data)) return JSON.parse(localStorage.getItem('vortex_kds_orders')) || [];

  const remoteMapped = data.map(item => ({
    store_id: storeId,
    id: item.id,
    origin: item.origin,
    client: item.client,
    address: item.address,
    payment: item.payment,
    cashGiven: item.cashgiven,
    change: item.change,
    time: item.time,
    date: item.date,
    dateFormatted: item.dateformatted,
    items: item.items || [],
    total: parseFloat(item.total) || 0,
    subtotal: Number(item.subtotal) || 0,
    discount: Number(item.discount) || 0,
    deliveryFee: Number(item.delivery_fee) || 0,
    deliveryDiscount: Number(item.delivery_discount) || 0,
    courierDue: item.courier_due == null ? null : Number(item.courier_due) || 0,
    couponCode: item.coupon_code || null,
    couponType: item.coupon_type || null,
    promotionId: item.promotion_id || null,
    promotionName: item.promotion_name || null,
    observation: item.observation,
    status: item.status || 'received',
    financialStatus: item.financial_status || 'paid',
    payment_status: item.payment_status || null,
    code: item.code || '',
    displayId: item.displayId || item.displayid || null,
    courier: item.courier || '',
    courier_member_id: item.courier_member_id || null,
    created_by: item.created_by || null
  }));

  // Entregadores recebem somente os pedidos atribuídos retornados pela RPC;
  // nunca mesclam uma lista local antiga que possa conter pedidos de outros motoboys.
  if (window.VORTEX_AUTH_CONTEXT?.profile_key === 'delivery') {
    try { localStorage.setItem('vortex_kds_orders', JSON.stringify(remoteMapped)); } catch (e) {}
    return remoteMapped;
  }

  let localOrders = [];
  try {
    localOrders = JSON.parse(localStorage.getItem('vortex_kds_orders')) || [];
    if (!Array.isArray(localOrders)) localOrders = [];
    localOrders = vortexScopeLocalRows('vortex_kds_orders', localOrders, storeId);
  } catch (e) {
    localOrders = [];
  }

  // Preserva o histórico local que pode não estar no recorte retornado pela RPC;
  // quando o mesmo ID existe na nuvem, a versão remota prevalece e limpa a pendência.
  const localMap = new Map(localOrders.map(order => {
    const safeOrder = { ...order };
    if (String(safeOrder.origin || '').toLowerCase().includes('delivery')) delete safeOrder.code;
    return [String(safeOrder.id), safeOrder];
  }));
  remoteMapped.forEach(remoteOrder => {
    const localOrder = localMap.get(String(remoteOrder.id)) || {};
    localMap.set(String(remoteOrder.id), {
      ...localOrder,
      ...remoteOrder,
      cloudSyncPending: false,
      displayId: remoteOrder.displayId || localOrder.displayId || localOrder.displayid || null
    });
  });

  const mergedOrders = Array.from(localMap.values());
  try { localStorage.setItem('vortex_kds_orders', JSON.stringify(mergedOrders)); } catch (e) {}
  return mergedOrders;
}

/**
 * REGRA CENTRAL DE CONSUMO DE ESTOQUE AO ENTRAR EM PREPARO (IDEMPOTENTE)
 */
async function processStockConsumptionForOrder(order, options = {}) {
  if (!order || !order.id) return { success: true, skipped: true, reason: 'no_order' };
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  if (!supabase || !storeId) return { success: false, skipped: false, error: new Error('Conexão ou estabelecimento não disponível para sincronizar o estoque.') };
  try {
    // O banco busca o pedido, a ficha técnica e os insumos. O navegador não
    // envia quantidades de baixa que poderiam ser adulteradas.
    const { data, error } = await supabase.rpc('rpc_consume_stock_for_order_secure', {
      p_store_id: storeId,
      p_order_id: String(order.id)
    });
    if (error) throw error;
    if (!data || data.success !== true) throw new Error((data && data.message) || 'O banco não confirmou o consumo do estoque.');
    if (options.refresh !== false) {
      const [cloudStock, cloudMovements] = await Promise.all([
        typeof dbFetchStock === 'function' ? dbFetchStock() : Promise.resolve(null),
        typeof dbFetchStockMovements === 'function' ? dbFetchStockMovements() : Promise.resolve(null)
      ]);
      if (Array.isArray(cloudStock)) localStorage.setItem('vortex_stock_items', JSON.stringify(cloudStock));
      if (Array.isArray(cloudMovements)) localStorage.setItem('vortex_stock_movements', JSON.stringify(cloudMovements));
    }
    return { success: true, skipped: !!data.skipped, movements: Number(data.movements) || 0, data };
  } catch (e) {
    console.error('Erro ao processar consumo automático de estoque:', e);
    return { success: false, skipped: false, error: e };
  }
}

let vortexStockRetryPromise = null;

// Recupera baixa de estoque que falhou depois de o KDS já ter entrado em preparo.
// A RPC do banco é idempotente por pedido/item/insumo; repetir não duplica baixa.
async function dbRetryPendingStockConsumption() {
  if (vortexStockRetryPromise) return await vortexStockRetryPromise;
  vortexStockRetryPromise = (async () => {
    const supabase = getSupabase();
    const storeId = await vortexGetCurrentStoreId();
    if (!supabase || !storeId) return { attempted: 0, succeeded: 0, failed: 0, skipped: true };

    if (typeof dbFetchKdsOrders === 'function') await dbFetchKdsOrders();
    let orders = [];
    try { orders = JSON.parse(localStorage.getItem('vortex_kds_orders') || '[]'); } catch (error) {}
    const preparing = (Array.isArray(orders) ? orders : []).filter(order => {
      if (!order || !order.id || order.cloudSyncPending === true) return false;
      const status = String(order.status || '').toLowerCase();
      const isFinishedTableOrder = status === 'finished' && /^Mesa\s/i.test(String(order.origin || ''));
      const orderDay = String(order.date || '').slice(0,10);
      const todayDay = new Date().toISOString().slice(0,10);
      const ageDays = orderDay ? Math.floor((Date.parse(todayDay)-Date.parse(orderDay))/86400000) : 9999;
      // Finished tables are reconciled only for the last 3 days; the atomic
      // close handles all new closures, avoiding a full historical rescan.
      return status === 'preparing' || (isFinishedTableOrder && ageDays >= 0 && ageDays <= 3);
    });
    if (!preparing.length) return { attempted: 0, succeeded: 0, failed: 0 };

    const results = [];
    // Sequencial para reduzir contenção quando vários pedidos consomem os mesmos insumos.
    for (const order of preparing) {
      results.push(await processStockConsumptionForOrder(order, { refresh: false }));
    }
    const failed = results.filter(result => !result || result.success !== true).length;
    const succeeded = results.length - failed;
    // Mesmo quando a RPC responde "já processado", atualizamos o cache: a
    // tentativa anterior pode ter confirmado no banco e perdido a resposta local.
    if (results.length) {
      const [cloudStock, cloudMovements] = await Promise.all([
        typeof dbFetchStock === 'function' ? dbFetchStock() : Promise.resolve(null),
        typeof dbFetchStockMovements === 'function' ? dbFetchStockMovements() : Promise.resolve(null)
      ]);
      if (Array.isArray(cloudStock)) localStorage.setItem('vortex_stock_items', JSON.stringify(cloudStock));
      if (Array.isArray(cloudMovements)) localStorage.setItem('vortex_stock_movements', JSON.stringify(cloudMovements));
    }

    if (failed) console.warn('Existem pedidos em preparo cuja baixa de estoque ainda não foi confirmada.', { attempted: results.length, succeeded, failed });
    return { attempted: results.length, succeeded, failed };
  })();

  try {
    return await vortexStockRetryPromise;
  } catch (error) {
    console.warn('Falha ao recuperar baixas de estoque pendentes:', error);
    return { attempted: 0, succeeded: 0, failed: 1, error };
  } finally {
    vortexStockRetryPromise = null;
  }
}

// Cancelamento Idempotente Central
async function dbCancelOrder(orderId, reason = 'Cancelado via operação') {
  const supabase = getSupabase();
  const resolved = await vortexResolveStoreIdForWrite();
  if (resolved.error || !resolved.storeId) return { success: false, error: resolved.error || new Error('Estabelecimento ativo não identificado.') };
  const cancelTimestamp = new Date().toISOString();

  if (supabase) {
    try {
      // A RPC recebe a loja ativa explicitamente e valida acesso/permissão no servidor.
      // Assim o cancelamento continua isolado mesmo para contas com várias lojas.
      const { data, error } = await supabase.rpc('rpc_cancel_order', {
        p_store_id: resolved.storeId,
        p_order_id: String(orderId),
        p_reason: reason
      });

      if (error) throw error;
      if (!data || data.success !== true) {
        return { success: false, error: new Error((data && data.message) || 'O banco não confirmou o cancelamento.') };
      }

      updateLocalCachesAfterCancel(orderId, reason, cancelTimestamp);
      return { success: true, data };
    } catch (clientErr) {
      return { success: false, error: clientErr };
    }
  }

  return { success: false, error: new Error('Conexão com o servidor indisponível. O cancelamento não foi realizado.') };
}

function updateLocalCachesAfterCancel(orderId, reason, timestamp) {
  try {
    let sales = JSON.parse(localStorage.getItem('vortex_sales_history')) || [];
    sales = sales.map(s => String(s.id) === String(orderId) ? { ...s, status: 'cancelled', financialStatus: 'reversed', cancellationReason: reason, cancelledAt: timestamp } : s);
    localStorage.setItem('vortex_sales_history', JSON.stringify(sales));

    let kds = JSON.parse(localStorage.getItem('vortex_kds_orders')) || [];
    kds = kds.map(k => String(k.id) === String(orderId) ? { ...k, status: 'cancelled', cancellationReason: reason, cancelledAt: timestamp } : k);
    localStorage.setItem('vortex_kds_orders', JSON.stringify(kds));
  } catch (e) {}
}

// Cancelamento individual de item: atualização transacional no KDS e na comanda.
async function dbCancelKdsItem(orderId, itemId, reason, billingAction) {
  const supabase = getSupabase();
  const resolved = await vortexResolveStoreIdForWrite();
  if (resolved.error || !resolved.storeId) return { success: false, error: resolved.error || new Error('Estabelecimento ativo não identificado.') };
  if (!supabase) return { success: false, error: new Error('Conexão com o servidor indisponível.') };

  const { data, error } = await supabase.rpc('rpc_cancel_kds_item', {
    p_order_id: String(orderId),
    p_item_id: String(itemId),
    p_reason: String(reason || 'Cancelado no KDS'),
    p_billing_action: billingAction === 'waive' ? 'waive' : 'charge'
  });
  if (error) return { success: false, error };
  if (!data || data.success !== true) return { success: false, error: new Error((data && data.message) || 'O banco não confirmou o cancelamento do item.') };

  try {
    const normalizedBillingAction = billingAction === 'waive' ? 'waive' : 'charge';
    const sales = JSON.parse(localStorage.getItem('vortex_sales_history')) || [];
    const updatedSales = (Array.isArray(sales) ? sales : []).map(sale => {
      if (String(sale.id) !== String(orderId)) return sale;
      const saleItems = (sale.items || [])
        .filter(item => normalizedBillingAction !== 'waive' || String(item.itemId || item.item_id) !== String(itemId))
        .map(item => String(item.itemId || item.item_id) === String(itemId)
          ? { ...item, status: 'cancelled', billingStatus: normalizedBillingAction, cancellationReason: reason, cancelledAt: new Date().toISOString() }
          : item);
      const subtotal = saleItems.reduce((sum,item) => sum + (
        Number.isFinite(Number(item.total)) && item.total != null
          ? Number(item.total)
          : (Number(item.price) || 0) * Number(item.qty || item.quantity || 1)
      ),0);
      const discount = Math.min(Number(sale.discount) || 0, subtotal);
      const deliveryFee = Number(sale.deliveryFee ?? sale.delivery_fee ?? 0) || 0;
      const deliveryDiscount = saleItems.length === 0
        ? deliveryFee
        : Number(sale.deliveryDiscount ?? sale.delivery_discount ?? 0) || 0;
      const total = Math.max(0, subtotal - discount + deliveryFee - deliveryDiscount);
      return { ...sale, items: saleItems, subtotal, discount, deliveryDiscount, total };
    });
    localStorage.setItem('vortex_sales_history', JSON.stringify(updatedSales));

    const localOrders = JSON.parse(localStorage.getItem('vortex_kds_orders')) || [];
    const updatedOrders = (Array.isArray(localOrders) ? localOrders : []).map(order => {
      if (String(order.id) !== String(orderId)) return order;
      const updatedItems = (order.items || []).map(item =>
        String(item.itemId || item.item_id) === String(itemId)
          ? { ...item, status: 'cancelled', billingStatus: normalizedBillingAction, cancellationReason: reason, cancelledAt: new Date().toISOString() }
          : item
      );
      const sale = updatedSales.find(item => String(item.id) === String(orderId));
      const subtotal = sale
        ? Number(sale.subtotal) || 0
        : updatedItems.reduce((sum,item) => item.billingStatus === 'waive' ? sum : sum + (Number(item.price) || 0) * Number(item.qty || item.quantity || 1),0);
      const discount = sale ? Number(sale.discount) || 0 : Number(order.discount) || 0;
      const deliveryFee = Number(order.deliveryFee ?? order.delivery_fee ?? sale?.deliveryFee ?? sale?.delivery_fee ?? 0) || 0;
      const allItemsWaived = updatedItems.length > 0 && updatedItems.every(item => item.billingStatus === 'waive');
      const deliveryDiscount = sale
        ? Number(sale.deliveryDiscount ?? sale.delivery_discount ?? 0) || 0
        : allItemsWaived ? deliveryFee : Number(order.deliveryDiscount ?? order.delivery_discount ?? 0) || 0;
      const total = sale
        ? Number(sale.total) || 0
        : Math.max(0, subtotal - discount + deliveryFee - deliveryDiscount);
      return {
        ...order, items: updatedItems, subtotal, discount, deliveryDiscount, total,
        status: updatedItems.length && updatedItems.every(item => item.status === 'cancelled') ? 'cancelled' : order.status
      };
    });
    localStorage.setItem('vortex_kds_orders', JSON.stringify(updatedOrders));
  } catch (cacheError) {
    console.warn('Não foi possível atualizar o cache local do KDS:', cacheError);
  }

  const carts = await dbFetchTableCarts();
  if (!carts.error && carts.data) {
    try { localStorage.setItem('vortex_table_carts', JSON.stringify(carts.data)); } catch (cacheError) {}
  }
  return { success: true, data };
}

// Estoque Helpers
async function dbSaveStock(stockData) {
  const supabase = getSupabase();
  if (!supabase) return { error: new Error('Supabase não inicializado') };
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { error: new Error('Estabelecimento ativo não identificado.') };

  const items = Array.isArray(stockData) ? stockData : [];
  if (!items.length) return { data: { success: true, processed: 0 }, error: null };

  const records = items.map(i => ({
    id: String(i.id),
    name: i.name,
    category: i.category,
    unit: i.unit,
    qty: parseFloat(i.qty) || 0,
    cost: i.cost == null ? null : (parseFloat(i.cost) || 0),
    min_stock: parseFloat(i.minStock) || 0,
    barcode: i.barcode || ''
  }));
  const { data, error } = await supabase.rpc('rpc_save_stock_items', {
    p_store_id: storeId,
    p_items: records
  });
  return { data, error };
}

async function dbDeleteStockItem(itemId) {
  const supabase = getSupabase();
  if (!supabase) return { error: new Error('Supabase não inicializado') };
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { error: new Error('Estabelecimento ativo não identificado.') };
  const { data, error } = await supabase.rpc('rpc_delete_stock_item', {
    p_store_id: storeId,
    p_item_id: String(itemId)
  });
  return { data, error };
}

async function dbAdjustStockItem(itemId, type, qty, unitCost, reason, idempotencyKey) {
  const supabase = getSupabase();
  if (!supabase) return { error: new Error('Supabase não inicializado') };
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { error: new Error('Estabelecimento ativo não identificado.') };
  const { data, error } = await supabase.rpc('rpc_adjust_stock_item', {
    p_store_id: storeId,
    p_item_id: String(itemId),
    p_type: String(type),
    p_qty: Number(qty) || 0,
    p_unit_cost: Number(unitCost) || 0,
    p_reason: String(reason || ''),
    p_idempotency_key: String(idempotencyKey || '')
  });
  return { data, error };
}

async function dbSaveStockMovements(movements) {
  return { error: new Error('Movimentações manuais precisam ser registradas junto com o ajuste de quantidade pelo módulo de Estoque.') };
}

async function dbFetchStockMovements() {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) {
    localStorage.setItem('vortex_stock_movements','[]');
    localStorage.removeItem('vortex_stock_movements_store_id');
    return [];
  }
  const supabase = getSupabase();
  if (!supabase) return null;
  const { data, error } = await supabase.rpc('rpc_get_stock_movements', { p_store_id: storeId });
  if (error || !Array.isArray(data)) return null;
  const movements = data.map(movement => ({
    id: movement.id,
    store_id: storeId,
    order_id: movement.order_id,
    item_id: movement.item_id,
    item_name: movement.item_name,
    type: movement.type,
    qty: Number(movement.qty) || 0,
    reason: movement.reason || '',
    idempotency_key: movement.idempotency_key || '',
    created_at: movement.created_at,
    date: movement.created_at ? new Date(movement.created_at).toLocaleString('pt-BR') : ''
  }));
  localStorage.setItem('vortex_stock_movements', JSON.stringify(movements));
  localStorage.setItem('vortex_stock_movements_store_id', String(storeId));
  return movements;
}async function dbFetchStock() {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) {
    localStorage.setItem('vortex_stock_items','[]');
    localStorage.removeItem('vortex_stock_items_store_id');
    return [];
  }
  const supabase = getSupabase();
  if (!supabase) return null;
  const { data, error } = await supabase.rpc('rpc_get_stock_items', { p_store_id: storeId });
  if (error || !Array.isArray(data)) return null;
  const items = data.map(i => ({
    id: i.id,
    store_id: storeId,
    name: i.name,
    category: i.category,
    unit: i.unit,
    qty: parseFloat(i.qty) || 0,
    cost: i.cost == null ? null : (parseFloat(i.cost) || 0),
    minStock: parseFloat(i.min_stock) || 0,
    barcode: i.barcode || ''
  }));
  localStorage.setItem('vortex_stock_items', JSON.stringify(items));
  localStorage.setItem('vortex_stock_items_store_id', String(storeId));
  return items;
}async function dbSaveFinancialEntry(entryData) {
  const supabase = getSupabase();
  if (!supabase) return { error: 'Supabase não inicializado' };
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { error: new Error('Estabelecimento ativo não identificado.') };
  const { data, error } = await supabase.from('vortex_financial').upsert([{
    store_id: storeId,
    id: String(entryData.id),
    type: entryData.type,
    description: entryData.description,
    value: parseFloat(entryData.value) || 0,
    date: entryData.date || new Date().toISOString().split('T')[0]
  }]);
  if (!error) localStorage.setItem('vortex_financial_entries_store_id', String(storeId));
  return { data, error };
}

async function dbSaveCashFinancialEntry(entryData, shiftId, movementData) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Supabase não inicializado.') };
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  const { data, error } = await supabase.rpc('rpc_record_cash_movement', {
    p_store_id: storeId,
    p_shift_id: String(shiftId || ''),
    p_entry_id: String(entryData.id || ''),
    p_type: String(entryData.type || ''),
    p_movement_type: String(movementData.type || ''),
    p_description: String(entryData.description || movementData.reason || ''),
    p_value: Number(entryData.value) || 0,
    p_date: String(entryData.date || new Date().toISOString().slice(0,10))
  });
  return { data, error };
}

async function dbFetchFinancialEntries() {
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) {
    try { localStorage.setItem('vortex_financial_entries','[]'); localStorage.removeItem('vortex_financial_entries_store_id'); } catch (storageError) {}
    return vortexMarkFetchArraySource([], false);
  }
  const cacheStoreId = localStorage.getItem('vortex_financial_entries_store_id');
  let localEntries = [];
  try { localEntries = JSON.parse(localStorage.getItem('vortex_financial_entries') || '[]') || []; } catch (storageError) {}
  if (!supabase || cacheStoreId !== String(storeId)) {
    if (cacheStoreId !== String(storeId) && localEntries.length) {
      try { localStorage.setItem('vortex_financial_entries_archive_' + (cacheStoreId || 'unscoped'), JSON.stringify(localEntries)); } catch (storageError) {}
      localEntries = [];
    }
    return vortexMarkFetchArraySource(localEntries, false);
  }
  const { data, error } = await supabase.from('vortex_financial').select('*').eq('store_id', storeId);
  if (error) return vortexMarkFetchArraySource(localEntries, false);
  const entries = vortexMarkFetchArraySource(Array.isArray(data) ? data : [], true);
  try {
    localStorage.setItem('vortex_financial_entries', JSON.stringify(entries));
    localStorage.setItem('vortex_financial_entries_store_id', String(storeId));
  } catch (storageError) {}
  return entries;
}

async function dbFetchCatalog() {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { products: [], groups: [], complements: [] };
  const cloud = await dbFetchStoreDocument('catalog');
  if (cloud && typeof cloud === 'object') {
    const catalog = {
      products: Array.isArray(cloud.products) ? cloud.products : [],
      groups: Array.isArray(cloud.groups) ? cloud.groups : [],
      complements: Array.isArray(cloud.complements) ? cloud.complements : []
    };
    // O cache só pode ser reutilizado dentro do mesmo estabelecimento.
    try {
      localStorage.setItem('vortex_products_catalog', JSON.stringify(catalog.products));
      localStorage.setItem('vortex_groups_catalog', JSON.stringify(catalog.groups));
      localStorage.setItem('vortex_complements_catalog', JSON.stringify(catalog.complements));
      localStorage.setItem('vortex_products_catalog_store_id', String(storeId));
      localStorage.setItem('vortex_groups_catalog_store_id', String(storeId));
      localStorage.setItem('vortex_complements_catalog_store_id', String(storeId));
    } catch (error) {
      console.warn('Não foi possível atualizar o cache local do catálogo:', error);
    }
    return catalog;
  }

  const cacheMarkers = {
    products: localStorage.getItem('vortex_products_catalog_store_id'),
    groups: localStorage.getItem('vortex_groups_catalog_store_id'),
    complements: localStorage.getItem('vortex_complements_catalog_store_id')
  };
  const cacheIsScoped = Object.values(cacheMarkers).every(marker => marker === String(storeId));
  if (!cacheIsScoped) {
    try {
      const oldProducts = localStorage.getItem('vortex_products_catalog');
      const oldGroups = localStorage.getItem('vortex_groups_catalog');
      const oldComplements = localStorage.getItem('vortex_complements_catalog');
      if (oldProducts) localStorage.setItem('vortex_products_catalog_archive_' + (cacheMarkers.products || 'unscoped'), oldProducts);
      if (oldGroups) localStorage.setItem('vortex_groups_catalog_archive_' + (cacheMarkers.groups || 'unscoped'), oldGroups);
      if (oldComplements) localStorage.setItem('vortex_complements_catalog_archive_' + (cacheMarkers.complements || 'unscoped'), oldComplements);
    } catch (error) {}
    return { products: [], groups: [], complements: [] };
  }

  return {
    products: JSON.parse(localStorage.getItem('vortex_products_catalog') || '[]') || [],
    groups: JSON.parse(localStorage.getItem('vortex_groups_catalog') || '[]') || [],
    complements: JSON.parse(localStorage.getItem('vortex_complements_catalog') || '[]') || []
  };
}

async function dbSaveCatalog(catalogData) {
  const payload = {
    products: Array.isArray(catalogData && catalogData.products) ? catalogData.products : [],
    groups: Array.isArray(catalogData && catalogData.groups) ? catalogData.groups : [],
    complements: Array.isArray(catalogData && catalogData.complements) ? catalogData.complements : []
  };
  return await dbSaveStoreDocument('catalog', payload);
}

async function dbSaveCoupons(coupons) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  const payload = Array.isArray(coupons) ? coupons : [];
  const result = await dbSaveStoreDocument('coupons', payload);
  if (!result?.error) {
    localStorage.setItem('vortex_coupons_catalog', JSON.stringify(payload));
    localStorage.setItem('vortex_coupons_catalog_store_id', String(storeId));
  }
  return result;
}

async function dbFetchCoupons() {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return null;
  const data = await dbFetchStoreDocument('coupons');
  if (Array.isArray(data)) {
    localStorage.setItem('vortex_coupons_catalog', JSON.stringify(data));
    localStorage.setItem('vortex_coupons_catalog_store_id', String(storeId));
    return data;
  }
  if (localStorage.getItem('vortex_coupons_catalog_store_id') === String(storeId)) {
    try { return JSON.parse(localStorage.getItem('vortex_coupons_catalog') || '[]'); } catch (error) {}
  }
  return null;
}
 
async function dbSaveBankAccounts(accounts) {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };
  const payload = Array.isArray(accounts) ? accounts : [];
  const result = await dbSaveStoreDocument('financial_bank_accounts', payload);
  if (!result?.error) {
    localStorage.setItem('vortex_bank_accounts', JSON.stringify(payload));
    localStorage.setItem('vortex_bank_accounts_store_id', String(storeId));
  }
  return result;
}

async function dbFetchBankAccounts() {
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) {
    localStorage.setItem('vortex_bank_accounts','[]');
    localStorage.removeItem('vortex_bank_accounts_store_id');
    return [];
  }
  const data = await dbFetchStoreDocument('financial_bank_accounts');
  if (Array.isArray(data)) {
    localStorage.setItem('vortex_bank_accounts', JSON.stringify(data));
    localStorage.setItem('vortex_bank_accounts_store_id', String(storeId));
    return data;
  }
  if (localStorage.getItem('vortex_bank_accounts_store_id') === String(storeId)) {
    try { return JSON.parse(localStorage.getItem('vortex_bank_accounts') || '[]'); } catch (error) {}
  }
  const old = localStorage.getItem('vortex_bank_accounts');
  if (old) {
    try { localStorage.setItem('vortex_bank_accounts_archive_' + (localStorage.getItem('vortex_bank_accounts_store_id') || 'unscoped'), old); } catch (error) {}
  }
  localStorage.setItem('vortex_bank_accounts','[]');
  return [];
}


async function dbSaveLoyalty(data) {
  return await dbSaveStoreDocument('loyalty', data && typeof data === 'object' ? data : {});
}

async function dbFetchLoyalty() {
  const data = await dbFetchStoreDocument('loyalty');
  return data && typeof data === 'object' ? data : null;
}

async function dbSaveCustomers(customers) {
  return await dbSaveStoreDocument('customers', Array.isArray(customers) ? customers : []);
}

async function dbFetchCustomers() {
  const data = await dbFetchStoreDocument('customers');
  return Array.isArray(data) ? data : null;
}

async function dbFetchRecipes() {
  // A nuvem é a fonte principal; o cache offline nunca atravessa estabelecimentos.
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) {
    localStorage.setItem('vortex_recipes_catalog','[]');
    localStorage.removeItem('vortex_recipes_catalog_store_id');
    return [];
  }
  const cloud = await dbFetchStoreDocument('recipes');
  if (Array.isArray(cloud)) {
    try {
      localStorage.setItem('vortex_recipes_catalog', JSON.stringify(cloud));
      localStorage.setItem('vortex_recipes_catalog_store_id', String(storeId));
    } catch (error) {}
    return cloud;
  }
  const cacheStoreId = localStorage.getItem('vortex_recipes_catalog_store_id');
  if (cacheStoreId === String(storeId)) {
    try {
      const cached = JSON.parse(localStorage.getItem('vortex_recipes_catalog') || '[]');
      return Array.isArray(cached) ? cached : [];
    } catch (error) { return []; }
  }
  try {
    const old = localStorage.getItem('vortex_recipes_catalog');
    if (old) localStorage.setItem('vortex_recipes_catalog_archive_' + (cacheStoreId || 'unscoped'), old);
  } catch (error) {}
  localStorage.setItem('vortex_recipes_catalog','[]');
  return [];
}

/* Documentos JSON separados por estabelecimento para módulos sem tabela própria. */
async function dbSaveStoreDocument(documentKey, documentData) {
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  if (!supabase) return { error: new Error('Supabase não inicializado') };
  if (!storeId) return { error: new Error('Estabelecimento ativo não identificado.') };
  const { data, error } = await supabase.rpc('rpc_save_store_document', {
    p_document_key: String(documentKey),
    p_data: documentData
  });
  if (!error) {
    const safeKey = String(documentKey).replace(/[^a-z0-9_-]/gi,'_');
    localStorage.setItem('vortex_store_document_' + safeKey + '_store_id', String(storeId));
  }
  return { data, error };
}

async function dbFetchStoreDocument(documentKey) {
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  if (!supabase || !storeId) return null;
  const { data, error } = await supabase.rpc('rpc_get_store_document', {
    p_document_key: String(documentKey)
  });
  if (error) return null;
  const safeKey = String(documentKey).replace(/[^a-z0-9_-]/gi,'_');
  localStorage.setItem('vortex_store_document_' + safeKey + '_store_id', String(storeId));
  return data;
}

// Comandas de mesa: persistência central por estabelecimento.
async function dbFetchTableCarts() {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Supabase não inicializado.') };
  const resolved = await vortexResolveStoreIdForWrite();
  if (resolved.error || !resolved.storeId) return { data: null, error: resolved.error || new Error('Estabelecimento ativo não identificado.') };

  const currentStoreId = String(resolved.storeId);
  const previousStoreId = localStorage.getItem('vortex_table_carts_store_id');
  let localCarts = {};
  try { localCarts = JSON.parse(localStorage.getItem('vortex_table_carts') || '{}') || {}; } catch (storageError) {}

  // Se a conta/loja mudou, esvazia o cache ativo antes da chamada de rede.
  // Assim, uma falha de conexão nunca mostra mesas de outro estabelecimento.
  if (previousStoreId !== currentStoreId) {
    if (Object.keys(localCarts).length) {
      const archiveKey = previousStoreId
        ? 'vortex_table_carts_archive_' + previousStoreId
        : 'vortex_table_carts_archive_unscoped';
      try { localStorage.setItem(archiveKey, JSON.stringify(localCarts)); } catch (storageError) {}
    }
    localStorage.setItem('vortex_table_carts', '{}');
    localCarts = {};
  }

  const { data, error } = await supabase.rpc('rpc_get_table_carts', { p_store_id: resolved.storeId });
  if (error) return { data: null, error };
  const remoteCarts = data && typeof data === 'object' ? data : {};
  const mergedCarts = { ...remoteCarts };

  Object.entries(localCarts).forEach(([tableNumber,cart]) => {
    if (cart && (cart.cloudSyncPending === true || cart.cloudSyncPendingDelete === true)) {
      mergedCarts[tableNumber] = cart;
    }
  });

  // Restaura somente pendências arquivadas que identificam esta mesma loja.
  const currentArchiveKey = 'vortex_table_carts_archive_' + currentStoreId;
  try {
    const archived = JSON.parse(localStorage.getItem(currentArchiveKey) || '{}') || {};
    Object.entries(archived).forEach(([tableNumber,cart]) => {
      if (cart && (cart.cloudSyncPending === true || cart.cloudSyncPendingDelete === true) && !mergedCarts[tableNumber]) {
        mergedCarts[tableNumber] = cart;
      }
    });
    localStorage.removeItem(currentArchiveKey);
  } catch (storageError) {}

  localStorage.setItem('vortex_table_carts', JSON.stringify(mergedCarts));
  localStorage.setItem('vortex_table_carts_store_id', currentStoreId);
  return { data: mergedCarts, error: null };
}

async function dbSaveTableCart(tableNumber, cartData) {
  const tableKey = String(Number(tableNumber));
  const markLocal = pending => {
    try {
      const local = JSON.parse(localStorage.getItem('vortex_table_carts') || '{}') || {};
      if (cartData == null) {
        if (pending) local[tableKey] = { ...(local[tableKey] || {}), cloudSyncPendingDelete: true };
        else delete local[tableKey];
      } else {
        local[tableKey] = { ...cartData, cloudSyncPending: !!pending, cloudSyncPendingDelete: false };
      }
      localStorage.setItem('vortex_table_carts', JSON.stringify(local));
    } catch (storageError) {}
  };

  const supabase = getSupabase();
  if (!supabase) {
    const activeStoreId = localStorage.getItem('vortex_active_store_id');
    if (activeStoreId && localStorage.getItem('vortex_table_carts_store_id') === activeStoreId) markLocal(true);
    return { data: null, error: new Error('Supabase não inicializado.') };
  }
  const resolved = await vortexResolveStoreIdForWrite();
  if (resolved.error || !resolved.storeId) return { data: null, error: resolved.error || new Error('Estabelecimento ativo não identificado.') };
  const cacheStoreId = localStorage.getItem('vortex_table_carts_store_id');
  if (cacheStoreId !== String(resolved.storeId)) {
    return { data: null, error: new Error('O cache de comandas ainda não foi carregado para este estabelecimento. Atualize as mesas antes de salvar.') };
  }
  const cartPayload = cartData == null ? null : { ...cartData };
  if (cartPayload) {
    delete cartPayload.cloudSyncPending;
    delete cartPayload.cloudSyncPendingDelete;
  }
  const { data, error } = await supabase.rpc('rpc_save_table_cart', {
    p_store_id: resolved.storeId,
    p_table_number: Number(tableNumber),
    p_cart: cartPayload
  });
  markLocal(!!error);
  return { data, error };
}

async function dbSavePublicQrEnabled(enabled) {
  const supabase = getSupabase();
  if (!supabase) return { error: new Error('Supabase não inicializado') };
  return await supabase.rpc('rpc_set_public_qr_enabled', { p_enabled: !!enabled });
}

async function dbFetchPublicQrEnabled() {
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  if (!supabase || !storeId) return false;
  const { data, error } = await supabase
    .from('vortex_public_store_settings')
    .select('qr_enabled')
    .eq('store_id', storeId)
    .maybeSingle();
  return !error && !!(data && data.qr_enabled);
}

/* Quantidade de mesas sincronizada por estabelecimento e validada também no banco. */
async function dbSyncPublicTableCount(localCount) {
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  if (!supabase || !storeId) return { data: null, error: new Error('Estabelecimento ativo não identificado.') };

  const tableSettings = await dbFetchStoreDocument('table_settings');
  const cloudCount = Number(tableSettings && tableSettings.totalTablesCount);
  if (Number.isInteger(cloudCount) && cloudCount >= 1 && cloudCount <= 200) {
    return { data: cloudCount, error: null };
  }

  const initialCount = Number.isInteger(Number(localCount))
    ? Math.max(1, Math.min(200, Number(localCount)))
    : 10;
  if (!window.VORTEX_AUTH_CONTEXT?.permissions?.includes('tables.manage_qr')) {
    return { data: initialCount, error: null };
  }
  const saved = await dbSaveStoreDocument('table_settings', { totalTablesCount: initialCount });
  if (saved && saved.error) return { data: null, error: saved.error };
  return { data: initialCount, error: null };
}

async function dbSavePublicTableCount(count) {
  const safeCount = Number(count);
  if (!Number.isInteger(safeCount) || safeCount < 1 || safeCount > 200) {
    return { error: new Error('A quantidade de mesas deve ficar entre 1 e 200.') };
  }
  return await dbSaveStoreDocument('table_settings', { totalTablesCount: safeCount });
}

async function dbFetchPublicTableRequests() {
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  if (!supabase || !storeId) return [];
  const { data, error } = await supabase
    .from('vortex_public_table_requests')
    .select('*')
    .eq('store_id', storeId)
    .eq('status', 'pending')
    .order('created_at', { ascending: false });
  return error ? [] : (data || []);
}

async function dbResolvePublicTableRequest(requestId) {
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  if (!supabase || !storeId) return { error: new Error('Estabelecimento ativo não identificado.') };
  return await supabase
    .from('vortex_public_table_requests')
    .update({ status: 'attended', handled_at: new Date().toISOString() })
    .eq('store_id', storeId)
    .eq('id', String(requestId));
}

async function dbSaveIntegration(platform, credentials) {
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  if (!supabase) return { error: new Error('Supabase não inicializado') };
  if (!storeId) return { error: new Error('Estabelecimento ativo não identificado.') };
  return await supabase.from('vortex_integrations').upsert([{
    store_id: storeId,
    platform: String(platform),
    connected: true,
    credentials: credentials || {},
    updated_at: new Date().toISOString()
  }], { onConflict: 'store_id,platform' });
}

async function dbFetchIntegrations() {
  const supabase = getSupabase();
  const storeId = await vortexGetCurrentStoreId();
  if (!supabase || !storeId) return [];
  const { data, error } = await supabase.rpc('rpc_get_integrations');
  return error || !Array.isArray(data) ? [] : data;
}

async function dbDeleteRecord(tableName, id) {
  const supabase = getSupabase();
  if (!supabase) return { error: 'Supabase não inicializado' };
  const storeId = await vortexGetCurrentStoreId();
  if (!storeId) return { error: new Error('Estabelecimento ativo não identificado.') };
  const { data, error } = await supabase.from(tableName).delete().eq('id', String(id)).eq('store_id', storeId);
  return { data, error };
}

// Funções Result
async function dbFetchSalesResult() {
  try {
    const data = await dbFetchSales();
    return { data, error: data && data.cloudConfirmed === false ? new Error('Consulta de vendas em modo de contingência local.') : null };
  } catch (err) { return { data: [], error: err }; }
}
async function dbFetchKdsOrdersResult() {
  try { return { data: await dbFetchKdsOrders(), error: null }; } catch (err) { return { data: [], error: err }; }
}
async function dbFetchRecipesResult() {
  try { return { data: await dbFetchRecipes(), error: null }; } catch (err) { return { data: [], error: err }; }
}
async function dbFetchFinancialEntriesResult() {
  try {
    const data = await dbFetchFinancialEntries();
    return { data, error: data && data.cloudConfirmed === false ? new Error('Consulta financeira em modo de contingência local.') : null };
  } catch (err) { return { data: [], error: err }; }
}
async function dbFetchCatalogResult() {
  try { return { data: await dbFetchCatalog(), error: null }; } catch (err) { return { data: { products: [] }, error: err }; }
}
async function dbFetchStoreSettingsResult() {
  try { return { data: await dbFetchStoreSettings(), error: null }; } catch (err) { return { data: null, error: err }; }
}


// ============================================================
// AUTENTICAÇÃO CENTRAL — SUPABASE AUTH
// Esta etapa disponibiliza login, sessão e proteção de acesso às páginas internas.
// A autorização por restaurante e a segurança dos dados dependem das políticas RLS.
// ============================================================

async function vortexSignIn(email, password) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };

  const { data, error } = await supabase.auth.signInWithPassword({
    email: String(email || '').trim(),
    password: String(password || '')
  });

  return { data, error };
}

async function vortexSignOut() {
  const supabase = getSupabase();
  if (!supabase) return { error: new Error('Conexão com Supabase indisponível.') };
  // Encerra somente a sessão desta aba; não revoga sessões independentes do mesmo usuário.
  const result = await supabase.auth.signOut({ scope: 'local' });
  if (!result.error && window.VortexStoreStorage) window.VortexStoreStorage.clearSession();
  return result;
}

async function vortexGetSession() {
  const supabase = getSupabase();
  if (!supabase) return { session: null, error: new Error('Conexão com Supabase indisponível.') };

  const { data, error } = await supabase.auth.getSession();
  return { session: data ? data.session : null, error };
}

async function vortexGetCurrentUser() {
  const supabase = getSupabase();
  if (!supabase) return { user: null, error: new Error('Conexão com Supabase indisponível.') };

  const { data, error } = await supabase.auth.getUser();
  return { user: data ? data.user : null, error };
}


async function vortexSignUp(email, password, storeData) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };

  const metadata = {
    store_name: String(storeData.store_name || '').trim(),
    contact_name: String(storeData.contact_name || '').trim(),
    document: String(storeData.document || '').trim(),
    whatsapp: String(storeData.whatsapp || '').trim(),
    legal_name: String(storeData.legal_name || '').trim()
  };

  const emailRedirectTo = new URL('login.html', window.location.href).href;
  const { data, error } = await supabase.auth.signUp({
    email: String(email || '').trim(),
    password: String(password || ''),
    options: {
      data: metadata,
      emailRedirectTo
    }
  });
  if (error) return { data, error };

  if (data && data.session) {
    const registration = await vortexCompleteStoreRegistration();
    if (registration.error) return { data, error: registration.error };
    return { data, registration, needsEmailConfirmation: false, error: null };
  }

  return { data, registration: null, needsEmailConfirmation: true, error: null };
}

async function vortexCompleteStoreRegistration() {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  const { data: sessionData, error: sessionError } = await supabase.auth.getSession();
  if (sessionError) return { data: null, error: sessionError };
  if (!sessionData || !sessionData.session) {
    return { data: null, error: new Error('Confirme seu e-mail e entre na sua conta para concluir o cadastro.') };
  }
  const { data, error } = await supabase.rpc('rpc_complete_store_registration');
  return { data, error };
}

async function vortexGetSubscription(storeId) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  const { data, error } = await supabase
    .from('vortex_subscriptions')
    .select('id, store_id, plan_code, status, trial_started_at, trial_ends_at, current_period_start, current_period_end, grace_period_ends_at')
    .eq('store_id', storeId)
    .maybeSingle();
  return { data, error };
}

async function vortexGetCurrentStoreId() {
  const supabase = getSupabase();
  if (!supabase) {
    window.VORTEX_ACTIVE_STORE_ID = null;
    window.VORTEX_ACTIVE_USER_ID = null;
    try { localStorage.removeItem('vortex_active_store_id'); } catch (storageError) {}
    return null;
  }
  const { data: userData, error: userError } = await supabase.auth.getUser();
  if (userError || !userData || !userData.user) {
    window.VORTEX_ACTIVE_STORE_ID = null;
    window.VORTEX_ACTIVE_USER_ID = null;
    try { localStorage.removeItem('vortex_active_store_id'); } catch (storageError) {}
    return null;
  }

  const userId = String(userData.user.id);
  if (window.VORTEX_ACTIVE_STORE_ID && String(window.VORTEX_ACTIVE_USER_ID || '') === userId) {
    return String(window.VORTEX_ACTIVE_STORE_ID);
  }

  const context = await vortexGetCurrentStoreContext();
  if (context.error || !context.store) {
    window.VORTEX_ACTIVE_STORE_ID = null;
    window.VORTEX_ACTIVE_USER_ID = userId;
    try { localStorage.removeItem('vortex_active_store_id'); } catch (storageError) {}
    return null;
  }

  const storeId = String(context.store.id);
  window.VORTEX_ACTIVE_STORE_ID = storeId;
  window.VORTEX_ACTIVE_USER_ID = userId;
  try { localStorage.setItem('vortex_active_store_id', storeId); } catch (storageError) {}
  return storeId;
}

async function vortexGetCurrentStoreContext() {
  const supabase = getSupabase();
  if (!supabase) return { store: null, subscription: null, error: new Error('Conexão com Supabase indisponível.') };

  const { data: userData, error: userError } = await supabase.auth.getUser();
  if (userError) return { store: null, subscription: null, error: userError };
  if (!userData || !userData.user) return { store: null, subscription: null, error: new Error('Entre na sua conta para consultar o estabelecimento.') };

  const { data: permissionContext, error: permissionError } = await supabase.rpc('rpc_get_my_permissions');
  if (permissionError || !permissionContext || !permissionContext.store_id) {
    return { store: null, subscription: null, error: permissionError || new Error('As permissões desta conta não foram encontradas.') };
  }

  const { data: store, error: storeError } = await supabase.rpc('rpc_get_my_store_context');
  if (storeError) return { store: null, subscription: null, error: storeError };
  if (!store || String(store.id) !== String(permissionContext.store_id)) {
    return { store: null, subscription: null, error: new Error('Não foi possível validar o estabelecimento ativo desta conta.') };
  }
  if (store.status !== 'active') {
    return { store: null, subscription: null, error: new Error('Este estabelecimento está inativo. Entre em contato com o suporte.') };
  }

  if (window.VortexStoreStorage) window.VortexStoreStorage.setStoreId(store.id, userData.user.id, permissionContext.role);
  else {
    window.VORTEX_ACTIVE_STORE_ID = String(store.id);
    window.VORTEX_ACTIVE_USER_ID = userData.user.id;
  }

  window.VORTEX_AUTH_CONTEXT = {
    ...permissionContext,
    user_id: userData.user.id,
    email: userData.user.email || permissionContext.email || '',
    store_name: store.name || ''
  };

  // Se as permissões mudaram desde a última sessão, remove apenas caches de
  // módulos que esta conta deixou de poder consultar. Os dados na nuvem não são alterados.
  try {
    const currentPermissions = new Set(Array.isArray(permissionContext.permissions) ? permissionContext.permissions : []);
    const previousSignature = localStorage.getItem('vortex_permission_cache_signature');
    const currentSignature = JSON.stringify(Array.from(currentPermissions).sort());
    if (previousSignature && previousSignature !== currentSignature) {
      const hasAny = keys => keys.some(key => currentPermissions.has(key));
      const clearKeys = keys => keys.forEach(key => localStorage.removeItem(key));
      if (!hasAny(['pdv.history','reports.view','finance.view'])) clearKeys(['vortex_sales_history']);
      // Qualquer mudança de permissões invalida a cópia local de pedidos; a nuvem devolverá novamente apenas os campos autorizados.\n      clearKeys(['vortex_kds_orders']);
      if (!currentPermissions.has('stock.view')) clearKeys(['vortex_stock_items','vortex_stock_movements']);
      if (!hasAny(['finance.view','reports.financial'])) clearKeys(['vortex_financial_entries','vortex_bank_accounts']);
      if (!currentPermissions.has('cash.view')) clearKeys(['vortex_closed_shifts','vortex_current_cash']);
      if (!currentPermissions.has('team.view')) clearKeys(['vortex_team_members','vortex_team_sync_pending']);
      if (!hasAny(['delivery.manage','delivery.manage_couriers'])) clearKeys(['vortex_couriers','vortex_courier_history']);
      if (!hasAny(['integrations.view','integrations.manage'])) {
        clearKeys(['vortex_integrations_data']);
      } else if (!currentPermissions.has('integrations.manage')) {
        try {
          const integrationCache = JSON.parse(localStorage.getItem('vortex_integrations_data') || '{}') || {};
          Object.keys(integrationCache).forEach(platform => {
            integrationCache[platform] = { connected: !!integrationCache[platform]?.connected, credentials: null };
          });
          localStorage.setItem('vortex_integrations_data', JSON.stringify(integrationCache));
        } catch (error) {
          clearKeys(['vortex_integrations_data']);
        }
      }
      if (!hasAny(['recipes.view','reports.view'])) clearKeys(['vortex_recipes_catalog','vortex_fichas_tecnicas']);
      if (!hasAny(['purchases.view','purchases.manage'])) clearKeys(['vortex_compras_data']);
      if (!hasAny(['accounts.view','accounts.manage'])) clearKeys(['vortex_contas_data']);
      if (!hasAny(['crm.view','crm.manage'])) clearKeys(['vortex_customers_catalog']);
      if (!currentPermissions.has('coupons.manage')) clearKeys(['vortex_coupons_catalog']);
      if (!currentPermissions.has('loyalty.manage')) clearKeys(['vortex_loyalty_settings','vortex_clients_loyalty','vortex_loyalty_rewards']);
      if (!hasAny(['catalog.view','delivery.manage'])) clearKeys(['vortex_products_catalog','vortex_groups_catalog','vortex_complements_catalog','vortex_cardapio_produtos','vortex_trash_catalog','vortex_synced_catalog']);
      if (!currentPermissions.has('tables.view')) clearKeys(['vortex_table_carts','vortex_total_tables','vortex_qr_enabled']);
      if (!hasAny(['fiscal.view','fiscal.manage'])) clearKeys(['vortex_fiscal_config','vortex_invoices_list']);
    }
    if (!currentPermissions.has('stock.view_costs')) {
      const costKeys = new Set(['cost','costPrice','custo','totalCost','unitCost','unit_cost','averageCost','average_cost']);
      const stripCosts = value => {
        if (Array.isArray(value)) return value.map(stripCosts);
        if (value && typeof value === 'object') {
          const safe = {};
          Object.keys(value).forEach(key => {
            if (!costKeys.has(key)) safe[key] = stripCosts(value[key]);
          });
          return safe;
        }
        return value;
      };
      ['vortex_stock_items','vortex_stock_movements','vortex_products_catalog','vortex_cardapio_produtos','vortex_synced_catalog','vortex_recipes_catalog','vortex_fichas_tecnicas'].forEach(key => {
        try {
          const raw = localStorage.getItem(key);
          if (raw) localStorage.setItem(key, JSON.stringify(stripCosts(JSON.parse(raw))));
        } catch (error) {}
      });
    }
    localStorage.setItem('vortex_permission_cache_signature', currentSignature);
  } catch (cachePolicyError) {
    console.warn('Não foi possível atualizar a política de cache das permissões:', cachePolicyError);
  }

  // Remove códigos antigos de Delivery do cache da conta atual.
  try {
    const cachedOrders = JSON.parse(localStorage.getItem('vortex_kds_orders') || '[]');
    if (Array.isArray(cachedOrders)) {
      let changed = false;
      const safeOrders = cachedOrders.map(order => {
        if (String(order.origin || '').toLowerCase().includes('delivery') && Object.prototype.hasOwnProperty.call(order, 'code')) {
          const safeOrder = { ...order };
          delete safeOrder.code;
          changed = true;
          return safeOrder;
        }
        return order;
      });
      if (changed) localStorage.setItem('vortex_kds_orders', JSON.stringify(safeOrders));
    }
  } catch (error) {
    console.warn('Não foi possível limpar códigos antigos do cache local de Delivery:', error);
  }

  const canViewSubscription = Array.isArray(permissionContext.permissions)
    && permissionContext.permissions.includes('subscription.view');
  const subscriptionResult = canViewSubscription
    ? await vortexGetSubscription(store.id)
    : { data: null, error: null };

  return {
    store,
    subscription: subscriptionResult.error ? null : subscriptionResult.data,
    subscriptionError: subscriptionResult.error || null,
    member: permissionContext,
    permissions: permissionContext.permissions || [],
    error: null
  };
}
async function vortexGetMyPermissions() {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  const { data, error } = await supabase.rpc('rpc_get_my_permissions');
  if (!error && data) window.VORTEX_AUTH_CONTEXT = data;
  return { data, error };
}

async function vortexAcceptStaffInvitation() {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  return await supabase.rpc('rpc_accept_staff_invitation');
}

async function vortexResolveLoginAccount() {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };

  const { data: state, error: stateError } = await supabase.rpc('rpc_get_my_account_state');
  if (stateError || !state) return { data: null, error: stateError || new Error('Não foi possível verificar o tipo da conta.') };

  if (state.state === 'unregistered') {
    const registration = await vortexCompleteStoreRegistration();
    if (registration.error) return registration;
  } else if (state.state === 'invitation_pending') {
    const accepted = await vortexAcceptStaffInvitation();
    if (accepted.error) return accepted;
  } else if (state.state !== 'active') {
    return { data: null, error: new Error('Esta conta está inativa ou precisa de revisão. Entre em contato com o proprietário da loja.') };
  }

  return await vortexGetMyPermissions();
}

async function vortexGetPermissionCatalog() {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  return await supabase.rpc('rpc_get_permission_catalog');
}

async function vortexGetMemberPermissionSettings(targetUserId) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  return await supabase.rpc('rpc_get_member_permission_settings', { p_target_user_id: String(targetUserId) });
}

async function vortexInviteStaff(staffRecordId, email, profileKey) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  return await supabase.functions.invoke('invite-staff', {
    body: {
      staff_record_id: String(staffRecordId),
      email: String(email || '').trim(),
      profile_key: String(profileKey || 'attendant')
    }
  });
}

async function vortexManageStaffAccount(staffRecordId, action) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  return await supabase.functions.invoke('manage-staff-account', {
    body: { staff_record_id: String(staffRecordId), action: String(action || '') }
  });
}

async function vortexManageStaffPermissions(targetUserId, profileKey, overrides, currentPassword) {
  const supabase = getSupabase();
  if (!supabase) return { data: null, error: new Error('Conexão com Supabase indisponível.') };
  return await supabase.functions.invoke('manage-staff-permissions', {
    body: {
      target_user_id: String(targetUserId),
      profile_key: String(profileKey || ''),
      overrides: Array.isArray(overrides) ? overrides : [],
      current_password: String(currentPassword || '')
    }
  });
}

async function vortexResetPassword(email) {
  const supabase = getSupabase();
  if (!supabase) return { error: new Error('Conexão com Supabase indisponível.') };
  const redirectTo = window.location.origin + window.location.pathname;
  return await supabase.auth.resetPasswordForEmail(String(email || '').trim(), { redirectTo });
}

async function vortexUpdatePassword(newPassword) {
  const supabase = getSupabase();
  if (!supabase) return { error: new Error('Conexão com Supabase indisponível.') };
  return await supabase.auth.updateUser({ password: String(newPassword || '') });
}

window.VortexAuth = {
  prepareLoginTab: vortexRotateTabAuthIdentity,
  tabUrl: vortexTabUrl,
  signIn: vortexSignIn,
  signUp: vortexSignUp,
  completeStoreRegistration: vortexCompleteStoreRegistration,
  getSubscription: vortexGetSubscription,
  getCurrentStoreContext: vortexGetCurrentStoreContext,
  getCurrentStoreId: vortexGetCurrentStoreId,
  resetPassword: vortexResetPassword,
  updatePassword: vortexUpdatePassword,
  signOut: vortexSignOut,
  getSession: vortexGetSession,
  getCurrentUser: vortexGetCurrentUser,
  requireAuthenticatedPage: vortexRequireAuthenticatedPage,
  resolveLoginAccount: vortexResolveLoginAccount,
  getMyPermissions: vortexGetMyPermissions,
  acceptStaffInvitation: vortexAcceptStaffInvitation,
  getPermissionCatalog: vortexGetPermissionCatalog,
  getMemberPermissionSettings: vortexGetMemberPermissionSettings,
  inviteStaff: vortexInviteStaff,
  manageStaffPermissions: vortexManageStaffPermissions,
  manageStaffAccount: vortexManageStaffAccount
};

const VORTEX_PAGE_PERMISSION_MAP = {
  'index.html': 'dashboard.view',
  'modulo-mensalidade.html': 'subscription.view',
  'modulo2-cardapio.html': 'catalog.view',
  'modulo3-pdv.html': 'pdv.view',
  'modulo5-mesas.html': 'tables.view',
  'modulo6-cardapio-online.html': 'catalog.view',
  'modulo7-8-kds-pedidos.html': 'kds.view',
  'modulo9-equipe.html': 'team.view',
  'modulo10-relatorios.html': 'reports.view',
  'modulo12-estoque.html': 'stock.view',
  'modulo13-fichas-tecnicas.html': 'recipes.view',
  'modulo14-compras.html': 'purchases.view',
  'modulo15-financeiro.html': 'finance.view',
  'modulo16-contas.html': 'accounts.view',
  'modulo17-caixa-turno.html': 'cash.view',
  'modulo18-crm.html': 'crm.view',
  'modulo19-fiscal.html': 'fiscal.view',
  'modulo21-delivery.html': 'delivery.manage',
  'modulo22-motoboy.html': 'delivery.route_view',
  'modulo-configuracoes.html': 'settings.view',
  'modulo-dados-estabelecimento.html': 'settings.view',
  'modulo-minha-conta.html': 'dashboard.view',
  'modulo-seguranca.html': 'dashboard.view',
  'modulo-cupons.html': 'coupons.manage',
  'modulo-fidelidade.html': 'loyalty.manage',
  'modulo-impressoras.html': 'printers.manage',
  'modulo-integracoes.html': 'integrations.view',
  'modulo-marketing.html': 'marketing.manage'
};

const VORTEX_PERMISSION_LABELS = {
  'dashboard.view': 'Proprietário, Administrador, Gerente, Atendente, Cozinha e Entregador',
  'pdv.view': 'Proprietário, Administrador, Gerente e Atendente',
  'tables.view': 'Proprietário, Administrador, Gerente e Atendente',
  'delivery.view': 'Proprietário, Administrador, Gerente, Atendente e Entregador',
  'kds.view': 'Proprietário, Administrador, Gerente, Atendente e Cozinha',
  'team.view': 'Proprietário, Administrador e Gerente',
  'catalog.view': 'Proprietário, Administrador e Gerente',
  'recipes.view': 'Proprietário, Administrador e Gerente',
  'stock.view': 'Proprietário, Administrador e Gerente',
  'purchases.view': 'Proprietário, Administrador e Gerente',
  'finance.view': 'Proprietário, Administrador e Gerente',
  'accounts.view': 'Proprietário, Administrador e Gerente',
  'cash.view': 'Proprietário, Administrador, Gerente e Atendente',
  'reports.view': 'Proprietário, Administrador e Gerente',
  'crm.view': 'Proprietário, Administrador e Gerente',
  'coupons.manage': 'Proprietário, Administrador e Gerente',
  'loyalty.manage': 'Proprietário, Administrador e Gerente',
  'marketing.manage': 'Proprietário, Administrador e Gerente',
  'integrations.view': 'Proprietário e Administrador',
  'settings.view': 'Proprietário e Administrador',
  'printers.manage': 'Proprietário, Administrador e Gerente',
  'fiscal.view': 'Proprietário, Administrador e Gerente',
  'subscription.view': 'Proprietário e Administrador'
};

function vortexPermissionHas(permissionKey) {
  const permissions = window.VORTEX_AUTH_CONTEXT && window.VORTEX_AUTH_CONTEXT.permissions;
  return Array.isArray(permissions) && permissions.includes(permissionKey);
}

function vortexShowAccessDeniedModal(profiles) {
  if (!document.body || document.getElementById('vortexAccessDeniedOverlay')) return;
  const overlay = document.createElement('div');
  overlay.id = 'vortexAccessDeniedOverlay';
  overlay.innerHTML = `
    <section id="vortexAccessDeniedCard" role="dialog" aria-modal="true" aria-labelledby="vortexAccessDeniedTitle">
      <div class="vortex-access-denied-icon" aria-hidden="true">🔒</div>
      <h2 id="vortexAccessDeniedTitle">Acesso não autorizado</h2>
      <p>Seu perfil atual não tem permissão para acessar este módulo.</p>
      <p class="vortex-access-denied-profiles"><strong>Perfis autorizados:</strong> <span id="vortexAccessDeniedProfiles"></span></p>
      <p>Solicite ao proprietário uma revisão das suas permissões.</p>
      <div class="vortex-access-denied-actions"><button type="button" id="vortexAccessDeniedClose">Entendi</button></div>
    </section>`;
  document.body.appendChild(overlay);
  document.getElementById('vortexAccessDeniedProfiles').textContent = String(profiles || 'Proprietário e Administrador');
  const close = () => {
    overlay.remove();
    document.removeEventListener('keydown', escapeHandler);
  };
  const escapeHandler = event => { if (event.key === 'Escape') close(); };
  document.getElementById('vortexAccessDeniedClose').addEventListener('click', close);
  overlay.addEventListener('click', event => { if (event.target === overlay) close(); });
  document.addEventListener('keydown', escapeHandler);
  document.getElementById('vortexAccessDeniedClose').focus();
}

function vortexRenderEmployeeChrome(context) {
  if (!document.body) return;
  if (document.readyState === 'loading') {
    if (!window.__VORTEX_CHROME_WAITING) {
      window.__VORTEX_CHROME_WAITING = true;
      document.addEventListener('DOMContentLoaded', function() {
        window.__VORTEX_CHROME_WAITING = false;
        vortexRenderEmployeeChrome(window.VORTEX_AUTH_CONTEXT);
      }, { once: true });
    }
    return;
  }

  if (context) {
    const profileLabels = {
      owner: 'Proprietário',
      administrator: 'Administrador',
      manager: 'Gerente',
      attendant: 'Atendente',
      kitchen: 'Equipe de cozinha',
      delivery: 'Entregador'
    };
    const profileLabel = profileLabels[context.profile_key] || 'Equipe';
    const displayName = context.display_name || context.email || 'Usuário';
    const header = document.querySelector('header');
  
    if (!document.getElementById('vortexEmployeeIdentity')) {
      const identity = document.createElement('div');
      identity.id = 'vortexEmployeeIdentity';
      identity.innerHTML = `
        <div class="vortex-identity-copy">
          <strong>${displayName.replace(/[<>]/g, '')}</strong>
          <span>${profileLabel} · <span class="vortex-connected">Conectado</span></span>
        </div>
        <div class="vortex-identity-actions">
          <button type="button" id="vortexLockButton">🔒 Bloquear tela</button>
          <button type="button" id="vortexSwitchButton">⇄ Trocar usuário</button>
        </div>`;
      if (header) header.appendChild(identity);
      else document.body.insertBefore(identity, document.body.firstChild);
      document.getElementById('vortexLockButton').addEventListener('click', function() { vortexShowLockScreen(false); });
      document.getElementById('vortexSwitchButton').addEventListener('click', vortexSwitchUser);
    }
  }

  const blockedPermission = new URLSearchParams(window.location.search).get('blocked');
  if (blockedPermission && !window.__VORTEX_BLOCKED_NOTICE_SHOWN) {
    window.__VORTEX_BLOCKED_NOTICE_SHOWN = true;
    const profiles = VORTEX_PERMISSION_LABELS[blockedPermission] || 'Proprietário e Administrador';
    window.setTimeout(() => vortexShowAccessDeniedModal(profiles), 150);
  }

  // Menu lateral canônico do Vortex Food.
  // A mesma estrutura é reconstruída em todos os módulos para impedir
  // diferenças de ordem, categorias duplicadas ou links esquecidos.
  const VORTEX_NAVIGATION_GROUPS = [
    {
      title: 'OPERACIONAL',
      items: [
        ['index.html', '📊', 'Dashboard'],
        ['modulo3-pdv.html', '💻', 'PDV / Caixa'],
        ['modulo5-mesas.html', '🍽️', 'Mesas & Comandas'],
        ['modulo21-delivery.html', '🛵', 'Delivery & Entregas'],
        ['modulo7-8-kds-pedidos.html', '👨‍🍳', 'KDS / Cozinha'],
        ['modulo-integracoes.html', '🔗', 'Integrações Delivery']
      ]
    },
    {
      title: 'PRODUTOS & PROMOÇÕES',
      items: [
        ['modulo2-cardapio.html', '📋', 'Cardápio & Produtos'],
        ['modulo6-cardapio-online.html', '🌐', 'Cardápio Online'],
        ['modulo13-fichas-tecnicas.html', '📖', 'Fichas Técnicas'],
        ['modulo-cupons.html', '🏷️', 'Cupons & Promoções'],
        ['modulo-fidelidade.html', '⭐', 'Fidelidade / Cashback']
      ]
    },
    {
      title: 'SUPRIMENTOS & CLIENTES',
      items: [
        ['modulo12-estoque.html', '📦', 'Estoque & Insumos'],
        ['modulo14-compras.html', '🛒', 'Compras & Cotações'],
        ['modulo18-crm.html', '👥', 'CRM & Clientes'],
        ['modulo-marketing.html', '💡', 'Ideias de Marketing']
      ]
    },
    {
      title: 'ADMINISTRAÇÃO',
      items: [
        ['modulo17-caixa-turno.html', '🔒', 'Fechamento de Caixa'],
        ['modulo15-financeiro.html', '💰', 'Financeiro & DRE'],
        ['modulo16-contas.html', '📄', 'Contas Pagar/Receber'],
        ['modulo9-equipe.html', '👔', 'Equipe & Permissões'],
        ['modulo19-fiscal.html', '🧾', 'Emissão Fiscal'],
        ['modulo10-relatorios.html', '📈', 'Relatórios'],
        ['modulo-impressoras.html', '🖨️', 'Impressoras & Bluetooth'],
        ['modulo-suporte.html', '💬', 'Suporte & Ajuda'],
        ['modulo-mensalidade.html', '💳', 'Pagamento Mensalidade']
      ]
    },
    {
      title: 'CONFIGURAÇÕES',
      items: [
        ['modulo-configuracoes.html', '⚙️', 'Configurações do Sistema']
      ]
    },
    {
      title: 'CONTA & ESTABELECIMENTO',
      items: [
        ['modulo-dados-estabelecimento.html', '🏪', 'Dados do Estabelecimento'],
        ['modulo-minha-conta.html', '👤', 'Minha conta'],
        ['modulo-seguranca.html', '🛡️', 'Segurança']
      ]
    }
  ];

  const currentNavigationPage = window.location.pathname.split('/').pop() || 'index.html';
  const escapeNavigationText = value => String(value).replace(/[&<>"']/g, char => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
  }[char]));

  document.querySelectorAll('.sidebar-nav').forEach(nav => {
    nav.innerHTML = VORTEX_NAVIGATION_GROUPS.map(group => `
      <div class="nav-section">
        <span class="nav-section-title">${escapeNavigationText(group.title)}</span>
        ${group.items.map(([href, icon, label]) => `
          <a href="${href}" class="nav-link${href === currentNavigationPage ? ' active' : ''}">
            <span class="nav-icon">${icon}</span>
            <span class="nav-text">${escapeNavigationText(label)}</span>
          </a>
        `).join('')}
      </div>
    `).join('');
    nav.dataset.vortexNavigationVersion = '2';
  });

  // Compatibilidade com páginas antigas que ainda usem .sidebar-menu.
  document.querySelectorAll('.sidebar-menu').forEach(nav => {
    nav.innerHTML = VORTEX_NAVIGATION_GROUPS.map(group => `
      <div class="menu-group">
        <div class="menu-group-label">${escapeNavigationText(group.title)}</div>
        ${group.items.map(([href, icon, label]) => `
          <a href="${href}" class="menu-item nav-link${href === currentNavigationPage ? ' active' : ''}">
            <span class="nav-icon">${icon}</span>
            <span class="nav-text">${escapeNavigationText(label)}</span>
          </a>
        `).join('')}
      </div>
    `).join('');
    nav.dataset.vortexNavigationVersion = '2';
  });

  if (context) {
    document.querySelectorAll('.nav-link[href]').forEach(link => {
      if (link.dataset.vortexPermissionApplied === 'true') return;
      const href = link.getAttribute('href') || '';
      const page = href.split('/').pop().split('?')[0];
      const permission = VORTEX_PAGE_PERMISSION_MAP[page];
      if (!permission) return;
      link.dataset.vortexPermissionApplied = 'true';
      const allowed = vortexPermissionHas(permission);
      const state = document.createElement('span');
      state.className = 'vortex-permission-state ' + (allowed ? 'is-allowed' : 'is-blocked');
      state.textContent = allowed ? '🔓✅' : '🔒❌';
      state.setAttribute('aria-label', allowed ? 'Acesso permitido' : 'Acesso bloqueado');
      state.title = allowed ? 'Acesso permitido' : 'Acesso bloqueado';
      link.appendChild(state);
      if (!allowed) {
        link.classList.add('vortex-nav-blocked');
        link.setAttribute('aria-disabled', 'true');
        link.addEventListener('click', function(event) {
          event.preventDefault();
          const profiles = VORTEX_PERMISSION_LABELS[permission] || 'Proprietário e Administrador';
          vortexShowAccessDeniedModal(profiles);
        });
      }
    });
  }

  if (!document.getElementById('vortexEmployeeChromeStyles')) {
    const style = document.createElement('style');
    style.id = 'vortexEmployeeChromeStyles';
    style.textContent = `
      #vortexEmployeeIdentity{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;width:100%;padding:10px 12px;margin-top:10px;border:1px solid var(--border,#334155);border-radius:10px;background:var(--bg-card,#1e293b);font-size:12px}
      .vortex-identity-copy{display:flex;flex-direction:column;gap:3px;color:var(--text-muted,#94a3b8)}
      .vortex-identity-copy strong{font-size:13px;color:var(--text-main,#f8fafc)}
      .vortex-connected{color:#22c55e;font-weight:700}
      .vortex-identity-actions{display:flex;gap:7px;flex-wrap:wrap}
      .vortex-identity-actions button{border:1px solid var(--border,#334155);border-radius:7px;background:transparent;color:var(--text-main,#f8fafc);padding:7px 9px;font-size:11px;font-weight:700;cursor:pointer}
      .vortex-permission-state{margin-left:auto;font-size:12px;font-weight:700;white-space:nowrap;letter-spacing:.02em}
      .vortex-permission-state.is-allowed{color:#22c55e}
      .vortex-permission-state.is-blocked{color:#f87171}
      .vortex-nav-blocked{opacity:.65;cursor:not-allowed}
      #vortexAccessDeniedOverlay{position:fixed;inset:0;z-index:100000;background:rgba(2,6,23,.76);backdrop-filter:blur(4px);display:flex;align-items:center;justify-content:center;padding:20px}
      #vortexAccessDeniedCard{width:min(100%,430px);background:var(--bg-card,#1e293b);color:var(--text-main,#f8fafc);border:1px solid var(--border,#475569);border-radius:18px;padding:26px;box-shadow:0 24px 80px rgba(0,0,0,.38);font-family:inherit}
      .vortex-access-denied-icon{width:48px;height:48px;display:grid;place-items:center;border-radius:14px;background:rgba(248,113,113,.13);font-size:25px;margin-bottom:14px}
      #vortexAccessDeniedCard h2{font-size:19px;margin:0 0 12px;color:var(--text-main,#f8fafc)}
      #vortexAccessDeniedCard p{font-size:13px;line-height:1.6;color:var(--text-muted,#cbd5e1);margin:8px 0}
      #vortexAccessDeniedCard .vortex-access-denied-profiles{padding:10px 12px;border:1px solid var(--border,#475569);border-radius:9px;background:rgba(148,163,184,.07)}
      #vortexAccessDeniedCard .vortex-access-denied-profiles strong{color:var(--text-main,#f8fafc)}
      .vortex-access-denied-actions{display:flex;justify-content:flex-end;margin-top:20px}
      #vortexAccessDeniedClose{border:0;border-radius:9px;background:#f97316;color:#fff;padding:10px 20px;font-size:13px;font-weight:700;cursor:pointer}
      #vortexAccessDeniedClose:hover{background:#ea580c}
      #vortexLockOverlay{position:fixed;inset:0;z-index:99999;background:rgba(2,6,23,.97);display:flex;align-items:center;justify-content:center;padding:20px}
      #vortexLockCard{width:min(100%,390px);background:#1e293b;color:#f8fafc;border:1px solid #475569;border-radius:16px;padding:24px}
      #vortexLockCard input{width:100%;padding:12px;margin:12px 0;background:#0f172a;color:#fff;border:1px solid #475569;border-radius:8px}
      #vortexLockCard button{padding:11px 14px;border:0;border-radius:8px;background:#f97316;color:#fff;font-weight:700;cursor:pointer}
      #vortexLockCard button:disabled{opacity:.65;cursor:wait}
      #vortexLockError{color:#fca5a5;font-size:12px;min-height:18px;line-height:1.5}
      @media(max-width:600px){#vortexEmployeeIdentity{align-items:flex-start}.vortex-identity-actions{width:100%}.vortex-identity-actions button{flex:1}}
    `;
    document.head.appendChild(style);
  }
}

const VORTEX_SESSION_LOCK_KEY = 'vf_session_locks_v1';

function vortexLockIdentity(context = window.VORTEX_AUTH_CONTEXT || {}) {
  const storeId = context.store_id || window.VORTEX_ACTIVE_STORE_ID;
  const userId = context.user_id || window.VORTEX_ACTIVE_USER_ID;
  if (!storeId || !userId) return null;
  return String(storeId) + '::' + String(userId);
}

function vortexReadSessionLocks() {
  const raw = localStorage.getItem(VORTEX_SESSION_LOCK_KEY);
  if (!raw) return {};
  try {
    const parsed = JSON.parse(raw);
    return parsed && parsed.locks && typeof parsed.locks === 'object' ? parsed.locks : {};
  } catch (error) {
    return {};
  }
}

function vortexSetSessionLocked(locked) {
  try {
    const identity = vortexLockIdentity();
    if (!identity) throw new Error('Identidade da sessão ainda não foi identificada.');
    const locks = vortexReadSessionLocks();
    if (locked) locks[identity] = new Date().toISOString();
    else delete locks[identity];

    if (Object.keys(locks).length) {
      const value = JSON.stringify({ locks: locks });
      localStorage.setItem(VORTEX_SESSION_LOCK_KEY, value);
      sessionStorage.setItem(VORTEX_SESSION_LOCK_KEY, value);
    } else {
      localStorage.removeItem(VORTEX_SESSION_LOCK_KEY);
      sessionStorage.removeItem(VORTEX_SESSION_LOCK_KEY);
    }
  } catch (error) {
    console.warn('Não foi possível atualizar o estado de bloqueio local:', error);
  }
}

function vortexIsSessionLocked(context = window.VORTEX_AUTH_CONTEXT || {}) {
  try {
    const identity = vortexLockIdentity(context);
    const locks = vortexReadSessionLocks();

    // Migra o marcador individual da versão anterior sem afetar outros funcionários.
    if (identity) {
      const legacyKey = 'vf_session_locked::' + identity;
      if (localStorage.getItem(legacyKey) === '1') {
        locks[identity] = new Date().toISOString();
        localStorage.setItem(VORTEX_SESSION_LOCK_KEY, JSON.stringify({ locks: locks }));
        localStorage.removeItem(legacyKey);
      }
      return Object.prototype.hasOwnProperty.call(locks, identity);
    }

    // Antes de identificar a conta, qualquer marcador exige que a página
    // permaneça oculta até que o contexto autenticado seja carregado.
    return Object.keys(locks).length > 0;
  } catch (error) {
    // Falha fechada: não libera a página se não conseguir consultar o marcador.
    return true;
  }
}
function vortexShowLockScreen(fromOtherTab = false) {
  if (document.getElementById('vortexLockOverlay')) return;
  const context = window.VORTEX_AUTH_CONTEXT || {};
  if (!fromOtherTab) vortexSetSessionLocked(true);

  const overlay = document.createElement('div');
  overlay.id = 'vortexLockOverlay';
  overlay.innerHTML = `
    <div id="vortexLockCard" role="dialog" aria-modal="true" aria-labelledby="vortexLockTitle">
      <div style="font-size:28px;margin-bottom:8px">🔒</div>
      <h2 id="vortexLockTitle" style="font-size:20px;margin-bottom:8px">Tela bloqueada</h2>
      <p style="font-size:13px;line-height:1.5;color:#cbd5e1">Esta sessão pertence a <strong>${String(context.display_name || context.email || 'este usuário').replace(/[<>]/g, '')}</strong>. Informe sua senha para continuar.</p>
      <input id="vortexUnlockPassword" type="password" autocomplete="current-password" placeholder="Sua senha" aria-label="Senha do usuário atual">
      <div id="vortexLockError" role="alert" aria-live="polite"></div>
      <button type="button" id="vortexUnlockButton">Desbloquear</button>
    </div>`;
  document.body.appendChild(overlay);

  const unlock = async function() {
    const button = document.getElementById('vortexUnlockButton');
    const errorBox = document.getElementById('vortexLockError');
    const passwordInput = document.getElementById('vortexUnlockPassword');
    const password = passwordInput ? passwordInput.value : '';
    if (!password) {
      errorBox.textContent = 'Digite sua senha para desbloquear a tela.';
      passwordInput?.focus();
      return;
    }

    button.disabled = true;
    button.textContent = 'Verificando...';
    errorBox.textContent = '';
    try {
      const supabase = getSupabase();
      if (!supabase) throw new Error('Conexão com Supabase indisponível. A tela continua bloqueada.');

      const { data: verification, error: verificationError } = await supabase.functions.invoke('verify-current-password', {
        body: { password }
      });
      if (verificationError) {
        let functionErrorBody = null;
        try {
          if (verificationError.context && typeof verificationError.context.json === 'function') {
            functionErrorBody = await verificationError.context.json();
          }
        } catch (parseError) {}

        if (verificationError.context?.status === 401
          && String(functionErrorBody?.error || '').toLowerCase().includes('senha incorreta')) {
          throw new Error('Senha incorreta.');
        }

        console.error('Falha ao chamar verify-current-password:', {
          name: verificationError.name,
          message: verificationError.message,
          status: verificationError.context?.status,
          body: functionErrorBody
        });
        throw new Error('Não foi possível conectar ao serviço de validação. Verifique sua conexão e tente novamente.');
      }
      if (!verification || verification.success !== true) {
        throw new Error((verification && verification.error) || 'Senha incorreta. A tela continua bloqueada.');
      }

      const freshContext = await vortexGetCurrentStoreContext();
      if (freshContext.error || !freshContext.store || String(freshContext.store.id) !== String(context.store_id)) {
        throw new Error('Esta conta não possui mais acesso ativo à loja. Entre em contato com o proprietário.');
      }

      const previousSignature = JSON.stringify([...(context.permissions || [])].sort());
      const currentSignature = JSON.stringify([...(freshContext.permissions || [])].sort());
      if (previousSignature !== currentSignature || context.profile_key !== freshContext.member?.profile_key) {
        vortexSetSessionLocked(false);
        window.location.reload();
        return;
      }

      vortexSetSessionLocked(false);
      overlay.remove();
    } catch (error) {
      errorBox.textContent = error && error.message ? error.message : 'Não foi possível desbloquear. A tela continua bloqueada.';
      passwordInput.value = '';
      passwordInput.focus();
    } finally {
      if (document.getElementById('vortexUnlockButton')) {
        button.disabled = false;
        button.textContent = 'Desbloquear';
      }
    }
  };

  document.getElementById('vortexUnlockButton').addEventListener('click', unlock);
  document.getElementById('vortexUnlockPassword').addEventListener('keydown', event => {
    if (event.key === 'Enter') unlock();
  });
  document.getElementById('vortexUnlockPassword').focus();
}

async function vortexSwitchUser() {
  vortexSetSessionLocked(false);
  const result = await vortexSignOut();
  if (result.error) {
    window.alert('Não foi possível encerrar a sessão. Tente novamente.');
    return;
  }
  window.location.href = vortexTabUrl('login.html?switch=1');
}

function vortexRequireAuthenticatedPage() {
  const protectedPages = new Set([
    'index.html',
    'modulo-mensalidade.html',
    'modulo2-cardapio.html',
    'modulo3-pdv.html',
    'modulo5-mesas.html',
    'modulo6-cardapio-online.html',
    'modulo7-8-kds-pedidos.html',
    'modulo9-equipe.html',
    'modulo10-relatorios.html',
    'modulo12-estoque.html',
    'modulo13-fichas-tecnicas.html',
    'modulo14-compras.html',
    'modulo15-financeiro.html',
    'modulo16-contas.html',
    'modulo17-caixa-turno.html',
    'modulo18-crm.html',
    'modulo19-fiscal.html',
    'modulo21-delivery.html',
    'modulo-configuracoes.html',
    'modulo-dados-estabelecimento.html',
    'modulo-minha-conta.html',
    'modulo-seguranca.html',
    'modulo-cupons.html',
    'modulo-fidelidade.html',
    'modulo-impressoras.html',
    'modulo-integracoes.html',
    'modulo-marketing.html',
    'modulo-suporte.html'
  ]);

  const currentPage = window.location.pathname.split('/').pop() || 'index.html';
  if (!protectedPages.has(currentPage)) return;

  // Evita exibir a página enquanto a sessão é validada.
  document.documentElement.style.visibility = 'hidden';
  const loginUrl = vortexTabUrl('login.html');
  const supabase = getSupabase();

  if (!supabase) {
    window.location.replace(loginUrl);
    return;
  }

  let redirecting = false;
  const redirectToLogin = function() {
    if (redirecting) return;
    redirecting = true;
    window.location.replace(loginUrl);
  };

  supabase.auth.onAuthStateChange(function(event) {
    if (event === 'SIGNED_OUT') redirectToLogin();
  });

  vortexGetSession()
    .then(function(result) {
      if (result.error || !result.session) {
        redirectToLogin();
        return;
      }

      // Identifica a loja antes de liberar a página. Assim, o armazenamento
      // local e as consultas dos módulos já começam no contexto correto.
      return vortexGetCurrentStoreContext().then(function(context) {
        if (context.error || !context.store) {
          console.error('Não foi possível identificar o estabelecimento ativo:', context.error);
          redirectToLogin();
          return;
        }
        const currentPage = window.location.pathname.split('/').pop() || 'index.html';
        if (currentPage === 'modulo22-motoboy.html' && window.VORTEX_AUTH_CONTEXT?.profile_key !== 'delivery') {
          window.location.replace(vortexTabUrl('modulo21-delivery.html'));
          return;
        }
        if (window.VORTEX_AUTH_CONTEXT?.profile_key === 'delivery' && currentPage !== 'modulo22-motoboy.html') {
          window.location.replace(vortexTabUrl('modulo22-motoboy.html'));
          return;
        }
        const requiredPermission = VORTEX_PAGE_PERMISSION_MAP[currentPage];
        if (requiredPermission && !vortexPermissionHas(requiredPermission)) {
          window.location.replace(vortexTabUrl('index.html?blocked=' + encodeURIComponent(requiredPermission)));
          return;
        }
        vortexRenderEmployeeChrome(window.VORTEX_AUTH_CONTEXT);
        // O overlay é criado enquanto o documento ainda está oculto, impedindo
        // que o painel apareça por um instante durante refresh ou restauração.
        if (vortexIsSessionLocked(window.VORTEX_AUTH_CONTEXT)) vortexShowLockScreen(true);
        document.documentElement.style.visibility = '';
      });
    })
    .catch(redirectToLogin);
}

// Mantém o bloqueio sincronizado entre abas abertas no mesmo dispositivo.
window.addEventListener('storage', function(event) {
  if (event.key !== VORTEX_SESSION_LOCK_KEY) return;
  if (vortexIsSessionLocked(window.VORTEX_AUTH_CONTEXT)) {
    vortexShowLockScreen(true);
  } else {
    try { sessionStorage.removeItem(VORTEX_SESSION_LOCK_KEY); } catch (error) {}
    const overlay = document.getElementById('vortexLockOverlay');
    if (overlay) {
      overlay.remove();
      window.location.reload();
    }
  }
});

// O bfcache restaura a página sem executar novamente todos os scripts.
// Por isso, revalida a sessão e o marcador antes de mostrar o conteúdo.
window.addEventListener('pageshow', async function(event) {
  if (!event.persisted) return;
  if (!vortexIsSessionLocked()) return;

  document.documentElement.style.visibility = 'hidden';
  try {
    const context = await vortexGetCurrentStoreContext();
    if (context && !context.error && context.store) {
      if (vortexIsSessionLocked(window.VORTEX_AUTH_CONTEXT)) {
        vortexShowLockScreen(true);
      } else {
        // A conta/loja validada não possui bloqueio ativo.
        document.documentElement.style.visibility = '';
      }
    } else {
      // Não apaga o marcador quando não foi possível validar a sessão.
      // Mantém a página bloqueada até uma validação confiável.
      vortexShowLockScreen(true);
    }
  } catch (error) {
    console.error('Não foi possível restaurar a tela bloqueada:', error);
    vortexShowLockScreen(true);
  } finally {
    document.documentElement.style.visibility = '';
  }
});

// Identidade central do estabelecimento: o mesmo nome é aplicado em todos os módulos.
let vortexSidebarCanonicalStoreName = '';
let vortexSidebarNameObserver = null;

function vortexSetSidebarStoreName(name) {
  const normalized = String(name || '').trim() || 'MEU ESTABELECIMENTO';
  vortexSidebarCanonicalStoreName = normalized;
  document.querySelectorAll('#sidebarStoreName').forEach(element => {
    if (element.textContent !== normalized) element.textContent = normalized;
  });
  return normalized;
}

async function vortexRefreshSidebarStoreName() {
  if (!document.getElementById('sidebarStoreName')) return;
  let localSettings = {};
  try { localSettings = JSON.parse(localStorage.getItem('vortex_store_settings') || '{}') || {}; } catch (error) {}

  let cloudSettings = null;
  let relationalSettings = null;
  try {
    await vortexGetCurrentStoreId();
    cloudSettings = await dbFetchStoreDocument('settings');
    relationalSettings = await dbFetchStoreSettings();
  } catch (error) {
    console.warn('Não foi possível atualizar o nome do estabelecimento pela nuvem:', error);
  }

  const savedName = cloudSettings && (cloudSettings.storeName || cloudSettings.store_name || cloudSettings.nome)
    || relationalSettings && relationalSettings.store_name
    || localSettings.storeName || localSettings.store_name || localSettings.nome;
  const normalized = vortexSetSidebarStoreName(savedName);

  try {
    localSettings.storeName = normalized;
    localStorage.setItem('vortex_store_settings', JSON.stringify(localSettings));
  } catch (error) {}

  const element = document.getElementById('sidebarStoreName');
  if (element && !vortexSidebarNameObserver && typeof MutationObserver !== 'undefined') {
    vortexSidebarNameObserver = new MutationObserver(() => {
      if (vortexSidebarCanonicalStoreName && element.textContent !== vortexSidebarCanonicalStoreName) {
        element.textContent = vortexSidebarCanonicalStoreName;
      }
    });
    vortexSidebarNameObserver.observe(element, { childList: true, characterData: true, subtree: true });
  }
}

// Aguarda o carregamento da tela e corrige nomes locais antigos ou desatualizados.
window.addEventListener('load', function() {
  setTimeout(function() { vortexRefreshSidebarStoreName(); }, 400);
});

// Ativa a verificação somente nas páginas internas listadas acima.
// Login, landing page e páginas públicas de clientes permanecem abertas.
vortexRequireAuthenticatedPage();
