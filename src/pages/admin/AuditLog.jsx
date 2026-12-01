import { useState } from 'react'
import { rpc } from '../../lib/supabase'
import { PageHead, Card, Loading, Empty, Badge, Kpi, Seg, useLoad } from '../../components/ui'
import { dateTime, ROLE_LABEL } from '../../lib/format'

const FILTERS = [
  { value: '', label: 'Everything' }, { value: 'payments', label: 'Payments' }, { value: 'dispatch', label: 'Dispatch' },
  { value: 'businesses', label: 'Businesses' }, { value: 'people', label: 'People' }, { value: 'fleet', label: 'Fleet' },
  { value: 'hubs', label: 'Hubs' }, { value: 'settings', label: 'Settings' },
]

const KIND = {
  businesses: 'Business', business: 'Business', vehicles: 'Vehicle', riders: 'Rider', profiles: 'Account', account: 'Account',
  settings: 'Setting', payment: 'Payment', order: 'Order', route: 'Route', hubs: 'Hub', hub: 'Hub',
}

// What happened, in words people use.
const ACTION = {
  insert: 'Added', update: 'Changed', delete: 'Removed', confirmed: 'Receipt confirmed', rejected: 'Receipt rejected',
  deactivated: 'Deactivated', reactivated: 'Reactivated', deleted: 'Deleted for good', prompted: 'Business prompted',
  delivery_override: 'Delivery code overridden', delivery_code_reissued: 'New delivery code sent', delay_notified: 'Customers told of a delay',
  cleared_for_dispatch: 'Cleared for dispatch', closed: 'Hub closed', reopened: 'Hub reopened',
  create_business: 'Business and owner created', create_staff: 'Staff account created', create_rider: 'Rider account created',
  reset_password: 'Password reset', deactivate: 'Account deactivated', reactivate: 'Account reactivated', promote_super_admin: 'Made super admin',
}

const FIELD = {
  active: 'Active', status: 'Status', role: 'Role', value: 'Value', vehicle_id: 'Vehicle', hub_id: 'Hub', zone: 'Zone', zones: 'Zones',
  licence_expiry: 'Licence expiry', availability: 'Availability', name: 'Name', phone: 'Phone', pickup_address: 'Pickup address',
  address: 'Address', must_change_password: 'Must change password', ops_lead: 'Operations lead', plate: 'Plate', capacity_bags: 'Carries',
}
const show = (v) => (v === null || v === undefined ? '—' : typeof v === 'object' ? JSON.stringify(v) : String(v))
const label = (a) => ACTION[a] || a.replace(/_/g, ' ').replace(/^./, (c) => c.toUpperCase())

function Changes({ e }) {
  if (e.orders) return <div className="small">{e.orders.map((o) => `${o.ref} ${o.cleared ? '✓' : '✕'}${o.warnings ? ` (${o.warnings} warning${o.warnings > 1 ? 's' : ''})` : ''}`).join(' · ')}</div>
  if (!e.changes?.length) return null
  return (
    <div className="small muted" style={{ overflowWrap: 'anywhere' }}>
      {e.changes.slice(0, 4).map((c) => <div key={c.field}>{FIELD[c.field] || c.field.replace(/_/g, ' ')}: {show(c.from)} → <b>{show(c.to)}</b></div>)}
      {e.changes.length > 4 && <div>+{e.changes.length - 4} more</div>}
    </div>
  )
}

function csv(rows) {
  const cell = (v) => `"${String(v ?? '').replace(/"/g, '""')}"`
  const lines = [['When', 'Who', 'Role', 'What', 'Record', 'Reason', 'Changes'].map(cell).join(',')]
  for (const e of rows) {
    lines.push([new Date(e.at).toISOString(), e.who, ROLE_LABEL[e.who_role] || e.who_role || '', label(e.action), `${KIND[e.entity] || e.entity} ${e.subject || e.entity_id || ''}`, e.reason || '',
      (e.changes || []).map((c) => `${c.field}: ${show(c.from)} -> ${show(c.to)}`).join('; ')].map(cell).join(','))
  }
  const url = URL.createObjectURL(new Blob([lines.join('\n')], { type: 'text/csv' }))
  const a = Object.assign(document.createElement('a'), { href: url, download: `ona-audit-${new Date().toISOString().slice(0, 10)}.csv` })
  a.click(); URL.revokeObjectURL(url)
}

export default function AuditLog() {
  const [kind, setKind] = useState('')
  const [search, setSearch] = useState('')
  const [term, setTerm] = useState('')
  const [more, setMore] = useState([])
  const [done, setDone] = useState(false)
  const page = useLoad(async () => {
    const [rows, mail] = await Promise.all([rpc('admin_audit', { p_entity: kind || null, p_search: term || null, p_limit: 100 }), rpc('email_status')])
    return { rows, mail }
  }, [kind, term])
  const rows = page.data ? [...page.data.rows, ...more] : []
  const older = async () => {
    const r = await rpc('admin_audit', { p_entity: kind || null, p_search: term || null, p_before: rows.at(-1)?.id, p_limit: 100 })
    setMore((m) => [...m, ...r]); if (r.length < 100) setDone(true)
  }
  const pick = (v) => { setKind(v); setMore([]); setDone(false) }
  const find = (e) => { e.preventDefault(); setTerm(search.trim()); setMore([]); setDone(false) }
  const mail = page.data?.mail

  return (
    <>
      <PageHead title="Audit log" sub="Every change to businesses, people, the fleet, hubs, settings and payments, and every route cleared for dispatch: who, when and why. Entries cannot be edited or deleted.">
        <button className="btn" disabled={!rows.length} onClick={() => csv(rows)}>Download CSV</button>
      </PageHead>
      {mail && (
        <div className="kpis">
          <Kpi icon="file" label="Customer e-mails sent (24 h)" value={mail.sent_24h} note={`Limit ${mail.cap} a day`} />
          <Kpi icon="clock" label="E-mails waiting" value={mail.waiting} tone={mail.waiting > 20 ? 'sun' : ''}
            note={mail.last_sent ? `Last sent ${dateTime(mail.last_sent)}` : 'None sent yet'} />
          <Kpi icon="alert" label="E-mails that failed" value={mail.failed} tone={mail.failed ? 'alert' : ''} note={mail.last_error ? mail.last_error.slice(0, 80) : 'No errors'} />
        </div>
      )}
      <Card title="Entries" pad={false} action={
        <form className="row" onSubmit={find} style={{ gap: 6 }}>
          <input value={search} onChange={(e) => setSearch(e.target.value)} placeholder="Search reason, person, action" aria-label="Search the audit log" style={{ minWidth: 0, width: 220 }} />
          <button className="btn sm">Search</button>
        </form>}>
        <div style={{ padding: '12px 16px 0' }}><Seg value={kind} onChange={pick} options={FILTERS} /></div>
        {!page.data ? <Loading error={page.error} /> : rows.length === 0 ? <Empty>Nothing recorded{kind || term ? ' for this filter' : ' yet'}.</Empty> : (
          <div className="table-wrap"><table>
            <thead><tr><th>When</th><th>Who</th><th>What</th><th>Record</th><th>Why / what changed</th></tr></thead>
            <tbody>{rows.map((e) => (
              <tr key={e.id}>
                <td className="nowrap small">{dateTime(e.at)}</td>
                <td>{e.who}{e.who_role && <div className="muted small">{ROLE_LABEL[e.who_role] || e.who_role}</div>}</td>
                <td><strong>{label(e.action)}</strong></td>
                <td><Badge tone="info">{KIND[e.entity] || e.entity}</Badge><div className="small" style={{ marginTop: 4, overflowWrap: 'anywhere' }}>{e.subject || <span className="muted mono">{String(e.entity_id || '').slice(0, 8)}</span>}</div></td>
                <td>{e.reason && <div className="small">{e.reason}</div>}<Changes e={e} /></td>
              </tr>
            ))}</tbody>
          </table></div>
        )}
        {rows.length >= 100 && !done && <div style={{ padding: 16 }}><button className="btn" onClick={older}>Show older entries</button></div>}
      </Card>
    </>
  )
}
