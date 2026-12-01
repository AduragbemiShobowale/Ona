import { useState } from 'react'
import { supabase, rpc } from '../../lib/supabase'
import { PageHead, Card, Loading, Empty, Badge, Kpi, Seg, Modal, ReasonModal, useLoad, useAction, q } from '../../components/ui'
import { naira, date, isoDay } from '../../lib/format'

const PO_STATUS = {
  draft: ['Draft', 'muted'], ordered: ['Sent to supplier', 'info'], part_received: ['Part received', 'warn'],
  received: ['Received', 'good'], cancelled: ['Cancelled', 'muted'],
}
const lineTotal = (it) => Number(it.qty_ordered) * Number(it.unit_cost)
const poTotal = (po) => po.purchase_order_items.reduce((a, it) => a + lineTotal(it), 0)
const outstanding = (po) => po.purchase_order_items.reduce((a, it) => a + Math.max(0, it.qty_ordered - it.qty_received) * Number(it.unit_cost), 0)

// Buying stock from suppliers: purchase orders, then receiving what arrives, which adds it to Stock.
// Only this business sees its suppliers and costs.
export default function Purchasing() {
  const data = useLoad(async () => {
    const [pos, suppliers, products] = await Promise.all([
      q(supabase.from('purchase_orders').select('*, suppliers(name, phone), purchase_order_items(id, product_id, qty_ordered, qty_received, unit_cost, products(name, sku))').order('created_at', { ascending: false })),
      q(supabase.from('suppliers').select('*').order('name')),
      q(supabase.from('products').select('id, sku, name, on_hand, reserved, low_stock_at, active').eq('active', true).order('name')),
    ])
    return { pos, suppliers, products }
  })
  const [tab, setTab] = useState('orders')
  const [edit, setEdit] = useState(null)       // purchase order being made or changed
  const [view, setView] = useState(null)       // purchase order opened
  const [receive, setReceive] = useState(null)
  const [cancel, setCancel] = useState(null)
  const [sup, setSup] = useState(null)         // supplier being added or changed
  const [run, busy] = useAction()

  if (!data.data) return <><PageHead title="Purchasing" /><Loading error={data.error} /></>
  const { pos, suppliers, products } = data.data
  const open = pos.filter((p) => ['ordered', 'part_received'].includes(p.status))
  const low = products.filter((p) => p.on_hand - p.reserved <= p.low_stock_at)
  const onOrder = (pid) => open.reduce((a, po) => a + po.purchase_order_items.filter((it) => it.product_id === pid).reduce((b, it) => b + it.qty_ordered - it.qty_received, 0), 0)
  const reload = () => { data.reload(); setView(null) }
  const send = (po) => run(() => rpc('set_purchase_order_status', { p_id: po.id, p_status: 'ordered', p_reason: null }), `${po.ref} marked as sent`).then(reload)
  const reorder = () => setEdit({ id: null, supplier: suppliers.find((s) => s.active)?.id || '', expected: isoDay(3), note: '',
    lines: low.filter((p) => !onOrder(p.id)).map((p) => ({ product_id: p.id, qty: Math.max(1, p.low_stock_at * 2 - (p.on_hand - p.reserved)), unit_cost: '' })) })

  return (
    <>
      <PageHead title="Purchasing" sub="Order stock from your suppliers and record what arrives. Received goods go straight into Stock. Only you see your suppliers and costs.">
        {suppliers.length > 0 && <button className="btn primary" onClick={() => setEdit({ id: null, supplier: suppliers.find((s) => s.active)?.id || '', expected: isoDay(3), note: '', lines: [{ product_id: '', qty: 1, unit_cost: '' }] })}>New purchase order</button>}
      </PageHead>
      <div className="kpis">
        <Kpi icon="truck" label="Waiting for delivery" value={open.length} note={open.length ? `${naira(open.reduce((a, p) => a + outstanding(p), 0))} still to arrive` : 'Nothing on order'} />
        <Kpi icon="file" label="Drafts" value={pos.filter((p) => p.status === 'draft').length} note="Not sent to a supplier yet" />
        <Kpi icon="alert" label="Low stock" value={low.length} tone={low.filter((p) => !onOrder(p.id)).length ? 'sun' : ''}
          note={low.length ? `${low.filter((p) => !onOrder(p.id)).length} not on order` : 'All above their low level'} />
        <Kpi icon="people" label="Suppliers" value={suppliers.filter((s) => s.active).length} />
      </div>
      {low.some((p) => !onOrder(p.id)) && suppliers.length > 0 && (
        <div className="notice warn" style={{ marginBottom: 16 }}>
          <strong>Running low: {low.filter((p) => !onOrder(p.id)).map((p) => `${p.name} (${p.on_hand - p.reserved} left)`).join(', ')}</strong>
          <div><button className="btn sm" onClick={reorder}>Start a purchase order for these</button></div>
        </div>
      )}
      <div style={{ marginBottom: 16 }}><Seg value={tab} onChange={setTab} options={[{ value: 'orders', label: 'Purchase orders', count: open.length }, { value: 'suppliers', label: 'Suppliers' }]} /></div>

      {tab === 'orders' && (
        <Card title="Purchase orders" pad={false}>
          {suppliers.length === 0 ? <Empty>Add a supplier first (Suppliers tab), then make your first purchase order.</Empty>
            : pos.length === 0 ? <Empty>No purchase orders yet.</Empty> : (
            <div className="table-wrap"><table>
              <thead><tr><th>Order</th><th>Supplier</th><th>Items</th><th>Cost</th><th>Expected</th><th>Status</th><th /></tr></thead>
              <tbody>{pos.map((po) => (
                <tr key={po.id} onClick={() => setView(po)} style={{ cursor: 'pointer' }}>
                  <td className="mono"><strong>{po.ref}</strong><div className="muted small">{date(po.created_at)}</div></td>
                  <td>{po.suppliers?.name}</td>
                  <td className="small">{po.purchase_order_items.map((it) => `${it.products?.name} × ${it.qty_ordered}`).join(', ')}</td>
                  <td className="mono">{naira(poTotal(po))}</td>
                  <td className="nowrap">{po.expected_on ? date(po.expected_on) : '—'}</td>
                  <td><Badge tone={PO_STATUS[po.status][1]}>{PO_STATUS[po.status][0]}</Badge></td>
                  <td onClick={(e) => e.stopPropagation()}><div className="row nowrap">
                    {po.status === 'draft' && <button className="btn sm" disabled={busy} onClick={() => send(po)}>Mark as sent</button>}
                    {['ordered', 'part_received'].includes(po.status) && <button className="btn sm primary" onClick={() => setReceive(po)}>Receive goods</button>}
                  </div></td>
                </tr>
              ))}</tbody>
            </table></div>
          )}
        </Card>
      )}

      {tab === 'suppliers' && (
        <div className="grid-main">
          <Card title="Suppliers" pad={false}>
            {suppliers.length === 0 ? <Empty>No suppliers yet.</Empty> : (
              <div className="table-wrap"><table>
                <thead><tr><th>Supplier</th><th>Contact</th><th>Orders</th><th>Status</th><th /></tr></thead>
                <tbody>{suppliers.map((s) => (
                  <tr key={s.id}>
                    <td><strong>{s.name}</strong>{s.address && <div className="muted small">{s.address}</div>}</td>
                    <td>{s.contact_name || '—'}<div className="muted small">{[s.phone, s.email].filter(Boolean).join(' · ')}</div></td>
                    <td>{pos.filter((p) => p.supplier_id === s.id).length}</td>
                    <td>{s.active ? <Badge tone="good">Active</Badge> : <Badge tone="muted">Not used</Badge>}</td>
                    <td><button className="btn sm" onClick={() => setSup({ ...s })}>Edit</button></td>
                  </tr>
                ))}</tbody>
              </table></div>
            )}
          </Card>
          <SupplierForm key={sup?.id || 'new'} s={sup} onDone={() => { setSup(null); data.reload() }} onCancel={() => setSup(null)} />
        </div>
      )}

      {edit && <PoModal po={edit} suppliers={suppliers.filter((s) => s.active)} products={products} onClose={() => setEdit(null)} onDone={() => { setTab('orders'); reload() }} />}
      {view && (
        <Modal wide title={`${view.ref} · ${view.suppliers?.name}`} onClose={() => setView(null)} footer={<>
          {['draft', 'ordered'].includes(view.status) && <button className="btn danger" onClick={() => setCancel(view)}>Cancel order</button>}
          <span className="spacer" />
          {view.status === 'draft' && <button className="btn" onClick={() => { setEdit({ id: view.id, supplier: view.supplier_id, expected: view.expected_on || '', note: view.note || '',
            lines: view.purchase_order_items.map((it) => ({ product_id: it.product_id, qty: it.qty_ordered, unit_cost: it.unit_cost })) }); setView(null) }}>Edit</button>}
          {view.status === 'draft' && <button className="btn primary" disabled={busy} onClick={() => send(view)}>Mark as sent to supplier</button>}
          {['ordered', 'part_received'].includes(view.status) && <button className="btn primary" onClick={() => { setReceive(view); setView(null) }}>Receive goods</button>}
        </>}>
          <dl className="dl" style={{ marginBottom: 16 }}>
            <dt>Status</dt><dd><Badge tone={PO_STATUS[view.status][1]}>{PO_STATUS[view.status][0]}</Badge></dd>
            <dt>Supplier</dt><dd>{view.suppliers?.name}{view.suppliers?.phone && ` · ${view.suppliers.phone}`}</dd>
            <dt>Made</dt><dd>{date(view.created_at)}</dd>
            {view.ordered_at && <><dt>Sent</dt><dd>{date(view.ordered_at)}</dd></>}
            <dt>Expected</dt><dd>{view.expected_on ? date(view.expected_on) : '—'}</dd>
            {view.received_at && <><dt>Received</dt><dd>{date(view.received_at)}</dd></>}
            {view.note && <><dt>Note</dt><dd>{view.note}</dd></>}
            {view.cancelled_reason && <><dt>Cancelled</dt><dd>{view.cancelled_reason}</dd></>}
          </dl>
          <div className="table-wrap"><table>
            <thead><tr><th>Product</th><th>Ordered</th><th>Received</th><th>Unit cost</th><th>Line</th></tr></thead>
            <tbody>{view.purchase_order_items.map((it) => (
              <tr key={it.id}><td>{it.products?.name}<div className="muted small mono">{it.products?.sku}</div></td><td>{it.qty_ordered}</td>
                <td>{it.qty_received}{it.qty_received < it.qty_ordered && view.status !== 'draft' && <div className="small warn-text">{it.qty_ordered - it.qty_received} to come</div>}</td>
                <td className="mono">{naira(it.unit_cost)}</td><td className="mono">{naira(lineTotal(it))}</td></tr>))}
              <tr><td colSpan={4}><strong>Total</strong></td><td className="mono"><strong>{naira(poTotal(view))}</strong></td></tr></tbody>
          </table></div>
        </Modal>
      )}
      {receive && <ReceiveModal po={receive} onClose={() => setReceive(null)} onDone={reload} />}
      {cancel && (
        <ReasonModal title={`Cancel ${cancel.ref}?`} danger confirm="Cancel purchase order" minLength={3} onClose={() => setCancel(null)}
          onSubmit={async (reason) => { await rpc('set_purchase_order_status', { p_id: cancel.id, p_status: 'cancelled', p_reason: reason }); reload() }}>
          <p>Nothing is added to stock. The order stays on record as cancelled.</p>
        </ReasonModal>
      )}
    </>
  )
}

function SupplierForm({ s, onDone, onCancel }) {
  const blank = { id: null, name: '', contact_name: '', phone: '', email: '', address: '', note: '', active: true }
  const [f, setF] = useState(s || blank)
  const [run, busy] = useAction()
  const set = (k) => (e) => setF({ ...f, [k]: e.target.type === 'checkbox' ? e.target.checked : e.target.value })
  const save = async (e) => {
    e.preventDefault()
    const r = await run(() => rpc('save_supplier', { p_id: f.id, p_name: f.name, p_contact: f.contact_name, p_phone: f.phone, p_email: f.email, p_address: f.address, p_note: f.note, p_active: f.active }),
      f.id ? 'Supplier updated' : 'Supplier added')
    if (r) { setF(blank); onDone() }
  }
  return (
    <Card title={f.id ? `Edit ${s?.name}` : 'Add a supplier'}>
      <form className="stack" onSubmit={save}>
        <label className="field">Supplier name<input value={f.name} onChange={set('name')} placeholder="Balogun Textiles" required /></label>
        <div className="grid-2">
          <label className="field">Contact person<input value={f.contact_name || ''} onChange={set('contact_name')} /></label>
          <label className="field">Phone<input value={f.phone || ''} onChange={set('phone')} /></label>
        </div>
        <label className="field">E-mail<input type="email" value={f.email || ''} onChange={set('email')} /></label>
        <label className="field">Address or market<input value={f.address || ''} onChange={set('address')} placeholder="Balogun Market, Lagos Island" /></label>
        <label className="field">Note<input value={f.note || ''} onChange={set('note')} placeholder="Delivers Tuesdays" /></label>
        {f.id && <label className="row"><input type="checkbox" checked={f.active} onChange={set('active')} /> Still buying from them</label>}
        <div className="row">
          {f.id && <button type="button" className="btn" onClick={() => { setF(blank); onCancel() }}>Cancel</button>}
          <button className="btn primary" disabled={busy}>{f.id ? 'Save supplier' : 'Add supplier'}</button>
        </div>
      </form>
    </Card>
  )
}

function PoModal({ po, suppliers, products, onClose, onDone }) {
  const [f, setF] = useState(po)
  const [run, busy] = useAction()
  const line = (i, k, v) => setF({ ...f, lines: f.lines.map((l, j) => (j === i ? { ...l, [k]: v } : l)) })
  const lines = f.lines.filter((l) => l.product_id && Number(l.qty) > 0)
  const total = lines.reduce((a, l) => a + Number(l.qty) * Number(l.unit_cost || 0), 0)
  const save = async () => {
    const r = await run(() => rpc('save_purchase_order', { p_id: f.id, p_supplier: f.supplier, p_expected: f.expected || null, p_note: f.note,
      p_items: lines.map((l) => ({ product_id: l.product_id, qty: Number(l.qty), unit_cost: Number(l.unit_cost || 0) })) }), f.id ? 'Purchase order saved' : 'Draft saved')
    if (r) { onDone(); onClose() }
  }
  return (
    <Modal wide title={f.id ? 'Edit purchase order' : 'New purchase order'} onClose={onClose} footer={<>
      <button className="btn" onClick={onClose}>Back</button>
      <button className="btn primary" disabled={busy || !f.supplier || lines.length === 0} onClick={save}>Save draft</button></>}>
      <div className="stack">
        <div className="grid-2">
          <label className="field">Supplier<select value={f.supplier} onChange={(e) => setF({ ...f, supplier: e.target.value })}>
            <option value="">Choose…</option>{suppliers.map((s) => <option key={s.id} value={s.id}>{s.name}</option>)}</select></label>
          <label className="field">Expected delivery<input type="date" value={f.expected} onChange={(e) => setF({ ...f, expected: e.target.value })} /></label>
        </div>
        <div className="table-wrap"><table>
          <thead><tr><th>Product</th><th>Quantity</th><th>Unit cost (₦)</th><th>Line</th><th /></tr></thead>
          <tbody>{f.lines.map((l, i) => {
            const p = products.find((x) => x.id === l.product_id)
            return (
              <tr key={i}>
                <td><select value={l.product_id} onChange={(e) => line(i, 'product_id', e.target.value)} aria-label="Product">
                  <option value="">Choose…</option>{products.map((x) => <option key={x.id} value={x.id}>{x.name} ({x.sku})</option>)}</select>
                  {p && <div className="muted small">{p.on_hand - p.reserved} free in stock</div>}</td>
                <td><input type="number" min="1" value={l.qty} onChange={(e) => line(i, 'qty', e.target.value)} style={{ width: 90 }} aria-label="Quantity" /></td>
                <td><input type="number" min="0" step="50" value={l.unit_cost} onChange={(e) => line(i, 'unit_cost', e.target.value)} style={{ width: 120 }} aria-label="Unit cost" /></td>
                <td className="mono">{naira(Number(l.qty || 0) * Number(l.unit_cost || 0))}</td>
                <td><button className="btn sm ghost" aria-label="Remove line" onClick={() => setF({ ...f, lines: f.lines.filter((_, j) => j !== i) })}>✕</button></td>
              </tr>)
          })}</tbody>
        </table></div>
        <div className="row between">
          <button className="btn sm" onClick={() => setF({ ...f, lines: [...f.lines, { product_id: '', qty: 1, unit_cost: '' }] })}>Add a product</button>
          <strong>Total {naira(total)}</strong>
        </div>
        <label className="field">Note for yourself<input value={f.note} onChange={(e) => setF({ ...f, note: e.target.value })} placeholder="Agreed on the phone with Mr Bayo" /></label>
        <p className="muted small">A product must be on your Stock list first. Saving keeps it as a draft; mark it as sent once you have placed the order with the supplier.</p>
      </div>
    </Modal>
  )
}

function ReceiveModal({ po, onClose, onDone }) {
  const [qty, setQty] = useState(Object.fromEntries(po.purchase_order_items.map((it) => [it.id, Math.max(0, it.qty_ordered - it.qty_received)])))
  const [close, setClose] = useState(false)
  const [note, setNote] = useState('')
  const [run, busy] = useAction()
  const got = Object.values(qty).reduce((a, n) => a + Number(n || 0), 0)
  const short = po.purchase_order_items.some((it) => it.qty_received + Number(qty[it.id] || 0) < it.qty_ordered)
  const save = async () => {
    const r = await run(() => rpc('receive_purchase_order', { p_id: po.id, p_lines: Object.entries(qty).map(([id, n]) => ({ item_id: Number(id), qty: Number(n || 0) })), p_close: close, p_note: note }),
      (st) => (st === 'received' ? `${po.ref} received; stock updated` : `Part delivery recorded; stock updated`))
    if (r) { onDone(); onClose() }
  }
  return (
    <Modal wide title={`Receive goods · ${po.ref}`} onClose={onClose} footer={<>
      <button className="btn" onClick={onClose}>Back</button>
      <button className="btn primary" disabled={busy || (got === 0 && !close)} onClick={save}>Add {got} to stock</button></>}>
      <p className="muted">Count what actually arrived. It is added to Stock now, and the stock history shows it came on {po.ref}.</p>
      <div className="table-wrap"><table>
        <thead><tr><th>Product</th><th>Ordered</th><th>Already in</th><th>Arrived now</th></tr></thead>
        <tbody>{po.purchase_order_items.map((it) => (
          <tr key={it.id}><td>{it.products?.name}</td><td>{it.qty_ordered}</td><td>{it.qty_received}</td>
            <td><input type="number" min="0" value={qty[it.id]} onChange={(e) => setQty({ ...qty, [it.id]: e.target.value })} style={{ width: 90 }} aria-label={`Arrived: ${it.products?.name}`} /></td></tr>))}</tbody>
      </table></div>
      <label className="field" style={{ marginTop: 12 }}>Note <span className="hint">Optional, e.g. the supplier's delivery note number</span><input value={note} onChange={(e) => setNote(e.target.value)} /></label>
      {short && <label className="row" style={{ marginTop: 8 }}><input type="checkbox" checked={close} onChange={(e) => setClose(e.target.checked)} /> Nothing more is coming: close this order</label>}
    </Modal>
  )
}
