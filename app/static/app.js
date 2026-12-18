const element = (id) => document.getElementById(id);
const selected = new Set();
const pageSize = 9;
const money = new Intl.NumberFormat('ru', {style: 'currency', currency: 'RUB'});
let token = sessionStorage.getItem('ticket_token');
let offset = 0;
let draftId;
let activeEvent;
let editingDraft;
let editedVenue;
let reportOffset = 0;
let orderRefresh;
let paymentMode;

function message(text = '') {
  element('status').textContent = text;
}

async function api(path, {method = 'GET', body} = {}) {
  const headers = token ? {Authorization: `Bearer ${token}`} : {};
  if (body && !(body instanceof FormData)) {
    headers['Content-Type'] = 'application/json';
    body = JSON.stringify(body);
  }
  const response = await fetch(`/api${path}`, {method, headers, body});
  const isJson = (response.headers.get('content-type') || '').includes('application/json');
  const data = isJson ? await response.json() : null;
  if (!response.ok) {
    const detail = data && typeof data.detail === 'string' ? data.detail : `Ошибка сервера (${response.status})`;
    throw new Error(detail);
  }
  return data;
}

function ui(tag, label, parent) {
  const node = document.createElement(tag);
  node.textContent = label;
  parent.append(node);
  return node;
}

function action(label, parent, handler) {
  const button = ui('button', label, parent);
  button.type = 'button';
  button.addEventListener('click', () => perform(handler));
  return button;
}

async function perform(handler) {
  message();
  try { await handler(); } catch (error) { message(error.message); }
}

function submit(id, handler) {
  element(id).addEventListener('submit', (event) => {
    event.preventDefault();
    const button = event.submitter;
    if (button) button.disabled = true;
    perform(() => handler(event.currentTarget || element(id))).finally(() => {
      if (button) button.disabled = id === 'booking' && selected.size === 0;
    });
  });
}

async function tab(id) {
  for (const section of document.querySelectorAll('.panel')) section.hidden = section.id !== id;
  for (const button of document.querySelectorAll('[data-tab]')) {
    if (button.dataset.tab === id) button.setAttribute('aria-current', 'page');
    else button.removeAttribute('aria-current');
  }
  element('account-tab').textContent = token ? 'Профиль' : 'Войти';
  element('account-forms').hidden = Boolean(token);
  element('logout').hidden = !token;
  if (id === 'afisha') await loadEvents();
  if (id === 'organizer') await organizer();
  if (id === 'reports') await setupReports();
  if (id === 'account') await orderHistory();
}

for (const button of document.querySelectorAll('[data-tab]')) {
  button.addEventListener('click', () => perform(() => tab(button.dataset.tab)));
}

const dateTime = (value) => new Date(value).toLocaleString('ru', {dateStyle: 'medium', timeStyle: 'short'});

async function loadEvents() {
  const search = new URLSearchParams(new FormData(element('search')));
  search.set('limit', String(pageSize + 1));
  search.set('offset', String(offset));
  const events = await api(`/events?${search}`);
  const list = element('events');
  list.replaceChildren();
  for (const item of events.slice(0, pageSize)) {
    const card = ui('article', '', list);
    ui('h3', item.name, card);
    ui('p', `${item.venue} · ${dateTime(item.starts_at)}`, card);
    action('Посмотреть места', card, () => showSeats(item.id, true));
  }
  if (!events.length) ui('p', 'Мероприятий по этому запросу нет.', list);
  element('previous').disabled = offset === 0;
  element('next').disabled = events.length <= pageSize;
}

submit('search', async () => { offset = 0; await loadEvents(); });
element('previous').onclick = () => perform(async () => { offset = Math.max(0, offset - pageSize); await loadEvents(); });
element('next').onclick = () => perform(async () => { offset += pageSize; await loadEvents(); });

async function showSeats(eventId, scroll = false) {
  const event = await api(`/events/${eventId}/seats`);
  activeEvent = eventId;
  selected.clear();
  element('book-button').disabled = true;
  element('seat-picker').hidden = false;
  element('event-title').textContent = event.name;
  const layout = element('seats');
  layout.replaceChildren();
  if (!event.sales_open) ui('p', 'Продажи сейчас закрыты.', layout);
  let zone;
  let row;
  let container;
  for (const seat of event.seats) {
    if (seat.zone !== zone) {
      zone = seat.zone;
      row = undefined;
      ui('h3', `${seat.zone} · ${money.format(seat.price)}`, layout);
    }
    if (seat.row_no !== row || !container) {
      row = seat.row_no;
      container = ui('div', '', layout);
      container.className = 'seat-row';
      ui('span', row === null ? 'Места' : `Ряд ${row}`, container);
    }
    const button = ui('button', String(seat.seat_no), container);
    button.disabled = !event.sales_open || !seat.available;
    button.setAttribute('aria-label', `${zone}, ${row === null ? '' : `ряд ${row}, `}место ${seat.seat_no}${seat.available ? '' : ', занято'}`);
    button.setAttribute('aria-pressed', 'false');
    button.onclick = () => {
      if (selected.has(seat.event_seat_id)) selected.delete(seat.event_seat_id);
      else if (selected.size < 20) selected.add(seat.event_seat_id);
      else return message('За один раз можно выбрать до 20 мест');
      button.setAttribute('aria-pressed', String(selected.has(seat.event_seat_id)));
      element('book-button').disabled = selected.size === 0;
    };
  }
  if (scroll) element('seat-picker').scrollIntoView({block: 'start'});
}

submit('booking', async (form) => {
  if (!token) {
    await tab('account');
    return message('Войдите, чтобы забронировать места');
  }
  const code = new FormData(form).get('promo_code').trim();
  const order = await api('/orders', {method: 'POST', body: {seat_ids: [...selected], promo_code: code || null}});
  showOrder(order);
  await showSeats(activeEvent);
  element('receipt').scrollIntoView({block: 'end'});
});

function showOrder(order) {
  clearTimeout(orderRefresh);
  const receipt = element('receipt');
  receipt.replaceChildren();
  const states = {held: 'Забронирован', paying: 'Идёт списание', paid: 'Оплачен', expired: 'Бронь истекла', cancelled: 'Отменён'};
  ui('h3', `Заказ № ${order.id} · ${states[order.status]}`, receipt);
  ui('p', `${money.format(order.amount)}${order.status === 'held' ? ` · бронь до ${dateTime(order.held_until)}` : ''}`, receipt);
  const pending = ['created', 'pending', 'waiting_for_capture'].includes(order.payment?.status);
  if (order.payment?.needs_review) {
    ui('p', 'Платёж требует проверки. Не оплачивайте повторно. Обратитесь в поддержку с номером заказа.', receipt);
  } else if (order.payment?.confirmation_url) {
    ui('p', 'Тестовый магазин ЮKassa. Используйте только тестовую карту.', receipt);
    action('Перейти к оплате в ЮKassa', receipt, () => location.assign(order.payment.confirmation_url));
  } else if (pending) {
    ui('p', order.payment.status === 'created' ? 'Создаём платёж…' : 'Проверяем результат оплаты…', receipt);
  } else if (order.status === 'held') {
    if (order.payment?.status === 'canceled') ui('p', 'Платёж отменён. Можно повторить до конца брони.', receipt);
    action(paymentMode === 'yookassa_test' ? 'Оплатить через ЮKassa (тест)' : 'Оплатить в эмуляторе', receipt, async () => {
      await api(`/orders/${order.id}/pay`, {method: 'POST', body: {}});
      await refreshOrder(order.id);
    });
  }
  for (const position of order.positions) {
    if (!position.ticket_id) continue;
    const line = ui('p', `${position.event} · ${position.zone}, место ${position.seat_no} `, receipt);
    if (position.ticket_status === 'active') {
      ui('small', `Код ${position.access_code} `, line);
      action('Вернуть билет', line, async () => {
        await api(`/tickets/${position.ticket_id}/refund`, {method: 'POST', body: {}});
        await refreshOrder(order.id);
        if (activeEvent) await showSeats(activeEvent);
      });
    } else {
      ui('small', position.ticket_status === 'void' ? 'Билет аннулирован' : 'Билет использован', line);
    }
  }
  for (const refund of order.refunds) {
    ui('p', `Возврат № ${refund.id} · ${money.format(refund.amount)} · ${refund.status === 'done' ? 'Подтверждён' : 'В обработке'}`, receipt);
  }
  const processingPayment = (pending || order.status === 'paying') && !order.payment?.needs_review;
  if (processingPayment || order.refunds.some((refund) => refund.status === 'pending')) {
    orderRefresh = setTimeout(() => perform(() => refreshOrder(order.id)), 2000);
  }
}

async function refreshOrder(id) {
  showOrder(await api(`/orders/${id}`));
}

async function organizer() {
  element('draft').hidden = true;
  element('event-tools').hidden = true;
  resetDraft();
  const list = element('owned-events');
  list.replaceChildren();
  if (!token) return ui('p', 'Войдите в учётную запись организатора.', list);
  const options = await api('/organizer/options');
  if (!options.organizers.length) return ui('p', 'У этой учётной записи нет доступа к организации.', list);
  for (const [field, values] of [['organizer_id', options.organizers], ['venue_id', options.venues]]) {
    const control = element('draft').elements[field];
    control.replaceChildren();
    for (const item of values) ui('option', item.name, control).value = item.id;
  }
  element('draft').hidden = false;
  const states = {draft: 'Черновик', published: 'Опубликовано', cancelled: 'Отменено', completed: 'Завершено'};
  for (const item of await api('/organizer/events')) {
    const line = ui('p', `${item.name} · ${states[item.status]} · Мест ${item.seats_count} `, list);
    if (item.status === 'draft') {
      action('Открыть', line, () => openDraft(item.id));
      action('Удалить черновик', line, async () => {
        if (!window.confirm(`Удалить черновик «${item.name}» и его места?`)) return;
        await api(`/organizer/events/${item.id}`, {method: 'DELETE'});
        await organizer();
      });
    }
    if (item.status === 'published') action('Отменить мероприятие', line, async () => {
      const reason = window.prompt('Причина отмены');
      if (!reason?.trim()) return;
      await api(`/organizer/events/${item.id}/cancel`, {method: 'POST', body: {reason}});
      await organizer();
      message('Мероприятие отменено. Возвраты поставлены в обработку.');
    });
  }
}

function resetDraft() {
  editingDraft = null;
  editedVenue = null;
  element('draft').reset();
  element('draft').elements.organizer_id.disabled = false;
  element('draft-form-title').textContent = 'Новый черновик';
  element('draft-save').textContent = 'Создать черновик';
  element('draft-reset').hidden = true;
}
element('draft-reset').onclick = () => {
  resetDraft();
  element('event-tools').hidden = true;
};

const dateFields = ['sales_start', 'sales_end', 'starts_at', 'ends_at'];
const localInputTime = (time) => {
  const date = new Date(time);
  return new Date(date.getTime() - date.getTimezoneOffset() * 60000).toISOString().slice(0, 16);
};

async function openDraft(id) {
  const draft = await api(`/organizer/events/${id}`);
  draftId = id;
  editingDraft = id;
  editedVenue = draft.venue_id;
  element('draft-title').textContent = draft.name;
  element('draft-form-title').textContent = 'Изменить черновик';
  element('draft-save').textContent = 'Сохранить';
  element('draft-reset').hidden = false;
  const form = element('draft');
  form.elements.organizer_id.disabled = true;
  for (const field of ['venue_id', 'name', 'description']) form.elements[field].value = draft[field] ?? '';
  for (const field of dateFields) form.elements[field].value = localInputTime(draft[field]);
  element('import-result').textContent = '';
  element('event-tools').hidden = false;
  updateZonePrices(draft.zones);
}

function updateZonePrices(zones) {
  const prices = element('zone-prices');
  prices.replaceChildren();
  for (const zone of zones) {
    const row = ui('div', '', prices);
    row.className = 'inline';
    const field = ui('label', `${zone.name} · Цена, ₽`, row);
    const price = ui('input', '', field);
    price.type = 'number'; price.min = '1'; price.step = '0.01'; price.value = zone.price;
    action('Сохранить цену', row, async () => {
      await api(`/organizer/events/${draftId}/zones/${zone.id}/price`, {method: 'PUT', body: {price: price.value}});
      message('Цена сохранена');
    });
  }
}

submit('draft', async (form) => {
  const body = Object.fromEntries(new FormData(form));
  for (const field of dateFields) body[field] = new Date(body[field]).toISOString();
  const path = editingDraft ? `/organizer/events/${editingDraft}` : '/organizer/events';
  if (editingDraft && Number(body.venue_id) !== editedVenue && !window.confirm('При смене площадки текущая рассадка будет удалена. Продолжить?')) return;
  const item = await api(path, {method: editingDraft ? 'PUT' : 'POST', body});
  await organizer();
  await openDraft(item.id);
  message('Черновик сохранён');
});

function importResult(result) {
  const lines = result.rejected.map(({line, reason}) => `Строка ${line} · ${reason}`);
  element('import-result').textContent = [`Добавлено ${result.added} · Уже есть ${result.already_present}`, ...lines].join('\n');
}
submit('import', async (form) => {
  importResult(await api(`/organizer/events/${draftId}/seats/import`, {method: 'POST', body: new FormData(form)}));
  updateZonePrices((await api(`/organizer/events/${draftId}`)).zones);
});
submit('template', async (form) => {
  importResult(await api(`/organizer/events/${draftId}/seats/template`, {method: 'POST', body: Object.fromEntries(new FormData(form))}));
  updateZonePrices((await api(`/organizer/events/${draftId}`)).zones);
});
element('publish').onclick = () => perform(async () => {
  await api(`/organizer/events/${draftId}/publish`, {method: 'POST'});
  await organizer();
  message('Мероприятие опубликовано');
});

for (const id of ['login', 'register']) {
  submit(id, async (form) => {
    const result = await api(`/auth/${id}`, {method: 'POST', body: Object.fromEntries(new FormData(form))});
    token = result.access_token;
    sessionStorage.setItem('ticket_token', token);
    form.reset();
    await tab('afisha');
    message('Вход выполнен');
  });
}
element('logout').onclick = () => perform(async () => {
  token = null;
  clearTimeout(orderRefresh);
  element('receipt').replaceChildren();
  sessionStorage.removeItem('ticket_token');
  await tab('account');
});

async function orderHistory() {
  const list = element('order-history');
  list.replaceChildren();
  if (!token) return;
  ui('h3', 'Мои заказы', list);
  for (const order of await api('/orders')) {
    action(`Заказ № ${order.id} · ${dateTime(order.created_at)}`, list, async () => {
      await tab('afisha');
      await refreshOrder(order.id);
      element('receipt').scrollIntoView();
    });
  }
}

const reportFields = {
  event_id: 'Событие', zone_id: 'Зона №', zone: 'Зона', price: 'Цена, ₽', capacity: 'Мест',
  held: 'В брони', sold: 'Продано', available: 'Свободно', ticket_id: 'Билет', event: 'Мероприятие',
  row_no: 'Ряд', seat_no: 'Место', holder_first_name: 'Имя', holder_last_name: 'Фамилия',
  status: 'Статус', order_id: 'Заказ', order_status: 'Статус заказа', discount: 'Скидка, ₽',
  charged: 'Списано, ₽', returned: 'Возвращено, ₽', refunded: 'Возвращено, ₽', name: 'Мероприятие',
  starts_at: 'Начало', sold_percent: 'Продано, %', refund_id: 'Возврат', order_item_id: 'Позиция',
  requested_at: 'Дата заявки', amount: 'Сумма, ₽', reason: 'Причина', attempt_status: 'Статус попытки',
  failure_reason: 'Причина отказа', organizer_id: 'Организация', month: 'Месяц', net: 'Выручка, ₽',
  change_from_previous_month: 'Изменение, ₽', cumulative_net: 'Накоплено, ₽', paid_positions: 'Оплачено мест',
  revenue_rank: 'Ранг зоны', total_orders: 'Заказов', paying: 'В оплате', paid: 'Оплачено',
  closed_unpaid: 'Закрыто без оплаты', total_requests: 'Всего заявок', confirmed_requests: 'Подтверждено',
  outstanding: 'К возврату, ₽', avg_confirmation_hours: 'Подтверждение, ч',
};

async function setupReports() {
  const form = element('report-form');
  const output = element('report-output');
  output.replaceChildren();
  form.hidden = !token;
  element('report-prev').disabled = true;
  element('report-next').disabled = true;
  if (!token) return ui('p', 'Войдите как организатор для просмотра отчётов.', output);
  const events = await api('/organizer/events');
  form.elements.event_id.replaceChildren();
  ui('option', 'Все', form.elements.event_id).value = '';
  for (const event of events) ui('option', event.name, form.elements.event_id).value = event.id;
  reportOffset = 0;
  await reportPage();
}

async function reportPage() {
  const fields = element('report-form').elements;
  const query = new URLSearchParams({limit: '21', offset: String(reportOffset)});
  fields.event_id.disabled = fields.report.value === 'monthly_turnover';
  if (fields.event_id.value && !fields.event_id.disabled) query.set('event_id', fields.event_id.value);
  const rows = await api(`/organizer/reports/${fields.report.value}?${query}`);
  element('report-prev').disabled = reportOffset === 0;
  element('report-next').disabled = rows.length <= 20;
  const output = element('report-output');
  output.replaceChildren();
  if (!rows.length) return ui('p', 'По выбранным условиям строк нет.', output);
  const table = ui('table', '', output);
  const columns = Object.keys(rows[0]);
  const heading = ui('tr', '', ui('thead', '', table));
  for (const column of columns) ui('th', reportFields[column] || column, heading).scope = 'col';
  const body = ui('tbody', '', table);
  for (const row of rows.slice(0, 20)) {
    const line = ui('tr', '', body);
    for (const column of columns) ui('td', row[column] ?? '—', line);
  }
}
submit('report-form', async () => { reportOffset = 0; await reportPage(); });
element('report-prev').onclick = () => perform(async () => { reportOffset = Math.max(0, reportOffset - 20); await reportPage(); });
element('report-next').onclick = () => perform(async () => { reportOffset += 20; await reportPage(); });

perform(async () => {
  await tab('afisha');
  paymentMode = (await api('/public-config')).payment_mode;
  const returnedOrder = new URLSearchParams(location.search).get('order_id');
  if (returnedOrder && /^\d+$/.test(returnedOrder) && token) {
    await refreshOrder(returnedOrder);
    element('receipt').scrollIntoView({block: 'center'});
    history.replaceState(null, '', location.pathname);
  }
});
