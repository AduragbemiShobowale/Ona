import { useState } from 'react'
import { rpc } from '../../lib/supabase'
import { PageHead, Card, Loading, Empty, Badge, Kpi, ReasonModal, useLoad, useAction } from '../../components/ui'
import { ZONES, date } from '../../lib/format'
import MapView from '../../components/Map'

const BLANK = { id: null, name: '', address: '', landmark: '', phone: '', zones: [] }

// Hubs are rider bases: where riders and vehicles start the day, and the zones each one covers.
// The super admin adds and edits them; Operations places riders and vehicles in them.
export default function Hubs({ readOnly }) {
  const list = useLoad(() => rpc('hub_list'))
  const [f, setF] = useState(BLANK)
  const [toggle, setToggle] = useState(null)
  const [run, busy] = useAction()
  const set = (k) => (e) => setF({ ...f, [k]: e.target.value })
  const flip = (z) => setF({ ...f, zones: f.zones.includes(z) ? f.zones.filter((x) => x !== z) : [...f.zones, z] })

  if (!list.data) return <><PageHead title="Hubs" /><Loading error={list.error} /></>
  const hubs = list.data
  const open = hubs.filter((h) => h.active)
  const covered = new Set(open.flatMap((h) => h.zones))
  const uncovered = ZONES.filter((z) => !covered.has(z))

  const save = async (e) => {
    e.preventDefault()
    const r = await run(() => rpc('save_hub', { p_id: f.id, p_name: f.name, p_address: f.address, p_zones: f.zones, p_landmark: f.landmark, p_phone: f.phone, p_lat: null, p_lng: null }),
      f.id ? 'Hub updated' : 'Hub added')
    if (r) { setF(BLANK); list.reload() }
  }
  const edit = (h) => setF({ id: h.id, name: h.name, address: h.address, landmark: h.landmark || '', phone: h.phone || '', zones: h.zones })

  return (
    <>
      <PageHead title="Hubs" sub={readOnly ? 'Where riders and vehicles are based. The super admin adds hubs; you place riders and vehicles in them under Riders & vehicles.'
        : 'Where riders and vehicles are based, and the zones each hub covers. Dispatch offers a hub’s own riders first for pickups in its zones.'} />
      <div className="kpis">
        <Kpi icon="map" label="Open hubs" value={open.length} note={`${hubs.length - open.length} closed`} />
        <Kpi icon="bike" label="Riders in hubs" value={open.reduce((a, h) => a + h.riders, 0)} note={`${open.reduce((a, h) => a + h.riders_available, 0)} available now`} />
        <Kpi icon="truck" label="Vehicles in hubs" value={open.reduce((a, h) => a + h.vehicles, 0)} />
        <Kpi icon="pin" label="Zones covered" value={`${ZONES.length - uncovered.length}/${ZONES.length}`} note={uncovered.length ? `Not covered: ${uncovered.slice(0, 3).join(', ')}${uncovered.length > 3 ? '…' : ''}` : 'Every zone has a hub'} tone={uncovered.length ? 'sun' : ''} />
      </div>
      <div className={readOnly ? 'stack-lg' : 'grid-main wide-table'}>
        <div className="stack-lg">
          <Card title="All hubs" pad={false}>
            {hubs.length === 0 ? <Empty>No hubs yet.{!readOnly && ' Add the first one: a name, an address and the zones it covers.'}</Empty> : (
              <div className="table-wrap"><table>
                <thead><tr><th>Hub</th><th>Zones</th><th>Riders</th><th>Vehicles</th><th>Waiting orders</th><th>Status</th>{!readOnly && <th />}</tr></thead>
                <tbody>{hubs.map((h) => (
                  <tr key={h.id}>
                    <td><strong>{h.name}</strong><div className="muted small">{h.address}{h.landmark ? ` · ${h.landmark}` : ''}</div>{h.phone && <div className="muted small mono">{h.phone}</div>}</td>
                    <td className="small">{h.zones.join(', ')}</td>
                    <td>{h.riders}<div className="muted small">{h.riders_available} available</div></td>
                    <td>{h.vehicles}</td>
                    <td>{h.waiting}<div className="muted small">{h.routes_today} route{h.routes_today === 1 ? '' : 's'} today</div></td>
                    <td>{h.active ? <Badge tone="good">Open</Badge> : <Badge tone="muted">Closed</Badge>}<div className="muted small">since {date(h.created_at)}</div></td>
                    {!readOnly && <td><div className="row nowrap">
                      <button className="btn sm" onClick={() => edit(h)}>Edit</button>
                      <button className="btn sm" onClick={() => setToggle(h)}>{h.active ? 'Close' : 'Reopen'}</button>
                    </div></td>}
                  </tr>
                ))}</tbody>
              </table></div>
            )}
          </Card>
          {hubs.length > 0 && (
            <Card title="Map">
              <MapView route={false} points={open.map((h) => ({ lat: h.lat, lng: h.lng, kind: 'pickup', label: h.name }))} />
              <p className="muted small" style={{ marginTop: 8 }}>Open hubs. A hub added without a pin sits on the centre of its first zone.</p>
            </Card>
          )}
        </div>
        {!readOnly && (
          <Card title={f.id ? `Edit ${f.name || 'hub'}` : 'Add a hub'}>
            <form className="stack" onSubmit={save}>
              <label className="field">Hub name <span className="hint">What riders call it</span><input value={f.name} onChange={set('name')} placeholder="Lekki Phase 1 base" required /></label>
              <label className="field">Address<input value={f.address} onChange={set('address')} placeholder="12 Admiralty Way, Lekki Phase 1" required /></label>
              <div className="grid-2">
                <label className="field">Landmark<input value={f.landmark} onChange={set('landmark')} /></label>
                <label className="field">Hub phone<input value={f.phone} onChange={set('phone')} /></label>
              </div>
              <div className="field">Zones it covers <span className="hint">Pickups in these zones go to this hub's riders first</span>
                <div className="slots" style={{ marginTop: 6 }}>{ZONES.map((z) => (
                  <button type="button" key={z} className={`slot ${f.zones.includes(z) ? 'on' : ''}`} onClick={() => flip(z)} aria-pressed={f.zones.includes(z)}>
                    <b>{z}</b><small>{f.zones.includes(z) ? 'Covered' : covered.has(z) ? 'Another hub' : 'No hub yet'}</small>
                  </button>))}</div>
              </div>
              <div className="row">
                {f.id && <button type="button" className="btn" onClick={() => setF(BLANK)}>Cancel</button>}
                <button className="btn primary" disabled={busy || !f.zones.length}>{busy ? 'Saving…' : f.id ? 'Save hub' : 'Add hub'}</button>
              </div>
            </form>
          </Card>
        )}
      </div>
      {toggle && (
        <ReasonModal title={`${toggle.active ? 'Close' : 'Reopen'} ${toggle.name}?`} minLength={5} danger={toggle.active}
          confirm={toggle.active ? 'Close hub' : 'Reopen hub'} onClose={() => setToggle(null)}
          onSubmit={async (reason) => { await rpc('set_hub_active', { p_id: toggle.id, p_active: !toggle.active, p_reason: reason }); list.reload() }}>
          {toggle.active && <p>A hub can close only when no riders or vehicles are left in it. Operations moves them under Riders & vehicles.</p>}
        </ReasonModal>
      )}
    </>
  )
}
