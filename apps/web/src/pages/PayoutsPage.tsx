import { useState } from 'react'
import { useSearchParams } from 'react-router-dom'
import { supabase } from '../supabase'
import { amountInWords, COMPANY, formatDate, gstOnCommission, gstPct, monthName, PAYMENT_MODES, rupees, toPaise, toRupees, todayISO } from '../chit'
import { csvRupees, errorText, fetchAll, must, useAsync, useAuth } from '../lib/data'
import { Badge, ConfirmModal, Empty, ExportButton, Loading, Modal, Money, PageHeader, Tabs } from '../components/ui'
import { ErrorMessage, Field, TextArea } from '../components/DataControls'
import { downloadXlsx } from '../lib/excel'
import { buildPrizeMoneyReport, PrizeReportRow } from '../lib/prizeMoneyReport'

const PAYOUT_SELECT = '*, auctions(month_label, discount_bid), memberships(ticket_no, customers(name, member_code, phone)), chit_groups(series, name)'

const PRIZE_REPORT_COLUMNS = [
  { label: 'S.NO', value: (row: PrizeReportRow) => row.serial },
  { label: 'AUCTION DATE', value: (row: PrizeReportRow) => row.auctionDate },
  { label: 'GRP NO', value: (row: PrizeReportRow) => row.group },
  { label: 'TK NO', value: (row: PrizeReportRow) => row.ticket },
  { label: 'NAME', value: (row: PrizeReportRow) => row.member },
  { label: 'CHEQ NO', value: (row: PrizeReportRow) => row.chequeNo },
  { label: 'CHIT VALUE (₹)', value: (row: PrizeReportRow) => row.chitValue },
  { label: 'F.MAN COMN (₹)', value: (row: PrizeReportRow) => row.foremanCommission },
  { label: 'DISCOUNT (₹)', value: (row: PrizeReportRow) => row.discount },
  { label: 'PRIZE AMOUNT (₹)', value: (row: PrizeReportRow) => row.prizeAmount },
  { label: 'PAYOUT AMOUNT (₹)', value: (row: PrizeReportRow) => row.payoutAmount },
  { label: 'FOREMAN DIV (₹)', value: (row: PrizeReportRow) => row.foremanDividend },
  { label: 'REMARKS', value: (row: PrizeReportRow) => row.remarks },
]

export default function PayoutsPage() {
  const auth = useAuth()
  const [params, setParams] = useSearchParams()
  const [view, setView] = useState<'payouts' | 'prize-report'>('payouts')
  const auctionId = params.get('auction') || ''
  const [groupId, setGroupId] = useState('')
  const [voucher, setVoucher] = useState<any>(null)
  const [error, setError] = useState('')
  const [marking, setMarking] = useState<any>(null)
  const [markBusy, setMarkBusy] = useState(false)

  const { data, error: loadError, loading, reload } = useAsync(async () => {
    const [auctions, payouts, groups, winnerDues, links] = await Promise.all([
      fetchAll(() => supabase.from('auctions').select('*, chit_groups(series,chit_value,rule_config), memberships!auctions_winner_membership_fkey(id, ticket_no, customers(name, member_code))').not('winner_membership', 'is', null).order('month_label')),
      fetchAll(() => supabase.from('payouts').select(PAYOUT_SELECT).order('voucher_no', { ascending: false })),
      fetchAll(() => supabase.from('chit_groups').select('id,series').order('series')),
      fetchAll(() => supabase.from('installment_status').select('installment_id,membership_id,month_label,balance').eq('prized', true).gt('balance', 0)),
      fetchAll(() => supabase.from('payout_receipts').select('payout_id,receipts(bp_adjustment,status)')),
    ])
    return { auctions, payouts, groups, winnerDues, links }
  }, [])

  const activeFor = (id: string) => data?.payouts.find(p => p.auction_id === id && p.status === 'ACTIVE')
  const pending = (data?.auctions ?? []).filter(a => !activeFor(a.id) && (!groupId || a.group_id === groupId))
  const history = (data?.payouts ?? []).filter(p => !groupId || p.group_id === groupId)
  const selected = data?.auctions.find(a => a.id === auctionId)
  // Payouts saved before instalments were deducted automatically: money was held back,
  // but the winner's month may still show as unpaid.
  const unmarked = history.filter(p => p.status === 'ACTIVE' && !p.instalment_deduction && !p.gst_amount && p.other_deductions > 0).flatMap(p => {
    const due = data?.winnerDues.find(d => d.membership_id === p.membership_id && d.month_label === p.auctions?.month_label)
    const used = (data?.links ?? []).filter(l => l.payout_id === p.id && l.receipts?.status === 'ACTIVE').reduce((s, l) => s + Number(l.receipts.bp_adjustment), 0)
    const amount = Math.min(Number(due?.balance ?? 0), Number(p.other_deductions) - used)
    return amount > 0 ? [{ payout: p, balance: Number(due.balance), amount }] : []
  })
  const reportAuctions = (data?.auctions ?? []).filter(a =>
    a.winner_membership && (!groupId || a.group_id === groupId))
  const { paid: paidReportRows, unpaid: unpaidReportRows } =
    buildPrizeMoneyReport(reportAuctions, data?.payouts ?? [])

  const exportPrizeReport = async () => {
    try {
      await downloadXlsx('prize-money-report', [
        { name: 'Paid Prizes', rows: paidReportRows, columns: PRIZE_REPORT_COLUMNS },
        { name: 'Unpaid Prizes', rows: unpaidReportRows, columns: PRIZE_REPORT_COLUMNS },
      ])
    } catch (e) {
      setError(`Could not create the prize money Excel report: ${e instanceof Error ? e.message : String(e)}`)
    }
  }

  const markMonthPaid = async () => {
    setMarkBusy(true)
    setError('')
    try {
      must(await supabase.rpc('record_payment', {
        p_membership_id: marking.payout.membership_id, p_month_label: marking.payout.auctions.month_label,
        p_amount: marking.amount, p_mode: 'Bid Prize', p_receipt_date: marking.payout.payout_date,
        p_received_by: auth.displayName, p_notes: `Paid from the bid prize (voucher ${marking.payout.voucher_no})`,
        p_bp_adjustment: marking.amount,
      }))
      setMarking(null)
      await reload()
    } catch (e) {
      setError(errorText(e))
    } finally {
      setMarkBusy(false)
    }
  }

  const cancel = async (payout: any) => {
    const reason = window.prompt(`Cancel payout voucher ${payout.voucher_no}? Enter the reason:`)
    if (!reason?.trim()) return
    const { error: e } = await supabase.from('payouts').update({ status: 'CANCELLED', cancelled_reason: reason.trim() }).eq('id', payout.id)
    setError(e ? errorText(e) : '')
    if (!e) await reload()
  }

  return <>
    <PageHeader title={view === 'payouts' ? 'Payouts' : 'Prize money report'}
      subtitle={view === 'payouts' ? 'Money paid to lift winners' : `Paid payout amounts and estimated unpaid prizes · ${formatDate(todayISO())}`}
      actions={view === 'payouts' ? <ExportButton filename="payouts.csv" rows={history} columns={[
        { label: 'Voucher', value: p => p.voucher_no }, { label: 'Date', value: p => p.payout_date }, { label: 'Group', value: p => p.chit_groups?.series },
        { label: 'Month', value: p => p.auctions?.month_label }, { label: 'Member', value: p => p.memberships?.customers?.name },
        { label: 'Ticket', value: p => p.memberships?.ticket_no }, { label: 'Gross (₹)', value: p => csvRupees(p.gross_amount) },
        { label: 'Bid/discount (₹)', value: p => csvRupees(p.bid_discount) }, { label: 'Commission (₹)', value: p => csvRupees(p.commission) },
        { label: 'Other deductions (₹)', value: p => csvRupees(p.other_deductions) }, { label: 'Net payout (₹)', value: p => csvRupees(p.net_payout) },
        { label: 'Mode', value: p => p.mode }, { label: 'Reference', value: p => p.ref_no }, { label: 'Status', value: p => p.status },
      ]} /> : <>
        <button onClick={() => { void exportPrizeReport() }}>⬇ Excel report</button>
        <button onClick={() => window.print()}>Print / PDF</button>
      </>} />
    <Tabs value={view} onChange={setView} tabs={[['payouts', 'Payouts'], ['prize-report', 'Prize money report']]} />
    {view === 'payouts' && <>
    <div className="filters">
      <select value={groupId} onChange={e => setGroupId(e.target.value)} aria-label="Group">
        <option value="">All groups</option>{data?.groups.map(g => <option key={g.id} value={g.id}>{g.series}</option>)}
      </select>
    </div>
    <ErrorMessage>{loadError || error}</ErrorMessage>
    <Loading show={loading && !data} />
    {data && <>
      <section className="card">
        <h3>Waiting for payout ({pending.length})</h3>
        {pending.length ? <div className="table-wrap"><table>
          <thead><tr><th>Group</th><th>Month</th><th>Winner</th><th className="r">Bid / discount</th><th className="r">Prize amount</th><th /></tr></thead>
          <tbody>{pending.map(a => <tr key={a.id}>
            <td>{a.chit_groups?.series}</td><td>{monthName(a.month_label)}</td>
            <td>#{a.memberships?.ticket_no} {a.memberships?.customers?.name}</td>
            <td className="r"><Money value={a.discount_bid} /></td><td className="r">{a.prize_amount != null ? <Money value={a.prize_amount} /> : '—'}</td>
            <td>{auth.isManager && <button className="small pri" onClick={() => setParams({ auction: a.id })}>Record payout</button>}</td>
          </tr>)}</tbody></table></div> : <Empty>All winners have been paid.</Empty>}
      </section>
      {auth.isManager && unmarked.length > 0 && <section className="card">
        <h3>Old payouts to check ({unmarked.length})</h3>
        <p className="muted small">Money was deducted from these prizes, but the winner's month still shows a balance. If the deduction included the instalment, mark the month paid. No cash is added to collections.</p>
        <div className="table-wrap"><table>
          <thead><tr><th>Voucher</th><th>Member</th><th>Group / month</th><th className="r">Deducted</th><th className="r">Month balance</th><th /></tr></thead>
          <tbody>{unmarked.map(row => <tr key={row.payout.id}>
            <td>{row.payout.voucher_no}</td><td>{row.payout.memberships?.customers?.name} <span className="muted small">#{row.payout.memberships?.ticket_no}</span></td>
            <td>{row.payout.chit_groups?.series} · {monthName(row.payout.auctions?.month_label)}</td>
            <td className="r"><Money value={row.payout.other_deductions} /></td><td className="r"><Money value={row.balance} /></td>
            <td><button className="small pri" onClick={() => { setError(''); setMarking(row) }}>Mark {rupees(row.amount)} paid</button></td>
          </tr>)}</tbody></table></div>
      </section>}
      <section className="card">
        <h3>Payout history</h3>
        {history.length ? <div className="table-wrap"><table>
          <thead><tr><th>Voucher</th><th>Date</th><th>Member</th><th>Group / month</th><th className="r">Gross</th><th className="r">Deductions</th>
            <th className="r">Net paid</th><th>Mode</th><th>Status</th><th /></tr></thead>
          <tbody>{history.map(p => <tr key={p.id} className={p.status === 'CANCELLED' ? 'struck' : ''}>
            <td>{p.voucher_no}</td><td>{formatDate(p.payout_date)}</td>
            <td>{p.memberships?.customers?.name} <span className="muted small">#{p.memberships?.ticket_no}</span></td>
            <td>{p.chit_groups?.series} · {monthName(p.auctions?.month_label)}</td>
            <td className="r"><Money value={p.gross_amount} /></td>
            <td className="r"><Money value={p.bid_discount + p.commission + p.other_deductions} /></td>
            <td className="r"><Money value={p.net_payout} strong /></td>
            <td>{p.mode}{p.ref_no ? <div className="muted small">{p.ref_no}</div> : null}</td>
            <td><Badge status={p.status} />{p.cancelled_reason && <div className="muted small">{p.cancelled_reason}</div>}</td>
            <td><button className="small" onClick={() => setVoucher(p)}>Voucher</button>{' '}
              {auth.isOwner && p.status === 'ACTIVE' && <button className="small" onClick={() => cancel(p)}>Cancel</button>}</td>
          </tr>)}</tbody></table></div> : <Empty>No payouts recorded yet.</Empty>}
      </section>
    </>}
    </>}
    {view === 'prize-report' && <>
      <div className="filters no-print">
        <select value={groupId} onChange={e => setGroupId(e.target.value)} aria-label="Group">
          <option value="">All groups</option>{data?.groups.map(g => <option key={g.id} value={g.id}>{g.series}</option>)}
        </select>
      </div>
      <ErrorMessage>{loadError || error}</ErrorMessage>
      <Loading show={loading && !data} />
      {data && <div className="prize-report">
        <section className="card">
          <h2>Paid prizes ({paidReportRows.length})</h2>
          {paidReportRows.length ? <div className="table-wrap"><table className="prize-report-table">
            <thead><tr>{PRIZE_REPORT_COLUMNS.map(column => <th key={column.label}>{column.label}</th>)}</tr></thead>
            <tbody>{paidReportRows.map(row => <PrizeReportTableRow key={`${row.group}-${row.serial}`} row={row} />)}</tbody>
            <PrizeReportTotals rows={paidReportRows} />
          </table></div> : <Empty>No paid prizes for this filter.</Empty>}
        </section>
        <section className="card">
          <h2>Unpaid prizes ({unpaidReportRows.length})</h2>
          {unpaidReportRows.length ? <div className="table-wrap"><table className="prize-report-table">
            <thead><tr>{PRIZE_REPORT_COLUMNS.map(column => <th key={column.label}>{column.label}</th>)}</tr></thead>
            <tbody>{unpaidReportRows.map(row => <PrizeReportTableRow key={`${row.group}-${row.serial}`} row={row} />)}</tbody>
            <PrizeReportTotals rows={unpaidReportRows} />
          </table></div> : <Empty>No unpaid prizes for this filter.</Empty>}
        </section>
      </div>}
    </>}
    {marking && <ConfirmModal title="Mark month paid from bid prize?"
      message={`${marking.payout.memberships?.customers?.name} (${marking.payout.chit_groups?.series} #${marking.payout.memberships?.ticket_no}): record ${rupees(marking.amount)} for ${monthName(marking.payout.auctions?.month_label)} as paid from voucher ${marking.payout.voucher_no}? The voucher itself does not change.`}
      confirmLabel="Mark paid" busy={markBusy} error={error}
      onCancel={() => { if (!markBusy) setMarking(null) }}
      onConfirm={() => { void markMonthPaid() }} />}
    {selected && view === 'payouts' && <Modal title="Record payout" wide onClose={() => setParams({})}>
      <PayoutForm auction={selected} onSaved={async payout => { setParams({}); await reload(); setVoucher(payout) }} />
    </Modal>}
    {voucher && <Modal title={`Payout voucher ${voucher.voucher_no}`} wide onClose={() => setVoucher(null)}>
      <Voucher p={voucher} />
      <div className="bar no-print"><button className="pri" onClick={() => window.print()}>Print / Save PDF</button><button onClick={() => setVoucher(null)}>Close</button></div>
    </Modal>}
  </>
}

function PrizeReportTableRow({ row }: { row: PrizeReportRow }) {
  return <tr>
    <td>{row.serial}</td><td>{row.auctionDate}</td><td>{row.group}</td><td>{row.ticket}</td><td>{row.member}</td><td>{row.chequeNo || '—'}</td>
    <td className="r">{row.chitValue.toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
    <td className="r">{row.foremanCommission.toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
    <td className="r">{row.discount.toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
    <td className="r">{row.prizeAmount.toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
    <td className="r">{row.payoutAmount.toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
    <td className="r">{row.foremanDividend.toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td><td>{row.remarks}</td>
  </tr>
}

function PrizeReportTotals({ rows }: { rows: PrizeReportRow[] }) {
  const total = (key: keyof Pick<PrizeReportRow, 'chitValue' | 'foremanCommission' | 'discount' | 'prizeAmount' | 'payoutAmount' | 'foremanDividend'>) =>
    rows.reduce((sum, row) => sum + row[key], 0)
  return <tfoot><tr>
    <td colSpan={6}>Total ({rows.length})</td>
    <td className="r">{total('chitValue').toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
    <td className="r">{total('foremanCommission').toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
    <td className="r">{total('discount').toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
    <td className="r">{total('prizeAmount').toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
    <td className="r">{total('payoutAmount').toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
    <td className="r">{total('foremanDividend').toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td><td />
  </tr></tfoot>
}

function PayoutForm({ auction, onSaved }: { auction: any; onSaved: (payout: any) => void }) {
  const pct = gstPct(auction.chit_groups)
  const [form, setForm] = useState<any>({
    other: '', mode: 'Bank Transfer', date: todayISO(), gst: toRupees(gstOnCommission(Number(auction.commission) || 0, pct)),
  })
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)
  const dues = useAsync(async () => {
    const [months, receipts] = await Promise.all([
      fetchAll(() => supabase.from('installment_status').select('installment_id,month_label,due_date,balance').eq('membership_id', auction.winner_membership)),
      fetchAll(() => supabase.from('receipts').select('id,bp_adjustment,payout_receipts(payouts(status))').eq('membership_id', auction.winner_membership)
        .eq('status', 'ACTIVE').eq('adjustments_applied', true).gt('bp_adjustment', 0)),
    ])
    const sum = (rows: any[], key: string) => rows.reduce((s, r) => s + Number(r[key]), 0)
    return {
      month: sum(months.filter(m => m.month_label === auction.month_label), 'balance'),
      other: sum(months.filter(m => m.month_label !== auction.month_label && m.due_date <= todayISO()), 'balance'),
      // BP adjustments already entered on Record Payment and not yet taken from a payout.
      adjusted: sum(receipts.filter(r => !r.payout_receipts?.some((l: any) => l.payouts?.status === 'ACTIVE')), 'bp_adjustment'),
    }
  }, [auction.id])
  const gross = Number(auction.chit_groups?.chit_value ?? 0)
  const commission = 0
  const monthDue = dues.data?.month ?? 0
  const instalment = form.instalment === undefined ? monthDue : toPaise(form.instalment)
  const adjusted = dues.data?.adjusted ?? 0
  const gst = toPaise(form.gst)
  const other = toPaise(form.other)
  const deductions = instalment + adjusted + gst + other
  const net = gross - auction.discount_bid - commission - deductions
  const tooMuch = Boolean(dues.data) && instalment > monthDue + dues.data!.other
  const problem = dues.error || (Math.min(instalment, gst, other) < 0 ? 'Deductions cannot be negative.'
    : tooMuch ? 'The instalment deduction is more than this member owes.'
      : net < 0 ? 'Deductions are more than the gross amount.' : error)

  const save = async () => {
    setBusy(true)
    setError('')
    try {
      const id = must(await supabase.rpc('record_payout', {
        p_auction_id: auction.id, p_instalment: instalment, p_already_adjusted: adjusted, p_gst: gst, p_other: other,
        p_deduction_notes: form.deductionNotes?.trim() || null, p_mode: form.mode, p_payout_date: form.date,
        p_bank: form.mode === 'Cash' ? null : form.bank?.trim() || null, p_ref_no: form.mode === 'Cash' ? null : form.ref?.trim() || null,
        p_notes: form.notes?.trim() || null,
      }))
      onSaved(must(await supabase.from('payouts').select(PAYOUT_SELECT).eq('id', id).single()))
    } catch (e) {
      setError(/payouts_one_active/.test(errorText(e)) ? 'This auction already has a payout.' : errorText(e))
    } finally {
      setBusy(false)
    }
  }

  return <div className="form">
    <p><b>#{auction.memberships?.ticket_no} {auction.memberships?.customers?.name}</b> ({auction.memberships?.customers?.member_code}) · {auction.chit_groups?.series} · {monthName(auction.month_label)}</p>
    {(dues.data?.other ?? 0) > 0 && <p className="warn-text">This member also has {rupees(dues.data!.other)} of other pending dues.{' '}
      <button className="small" onClick={() => setForm({ ...form, instalment: toRupees(monthDue + dues.data!.other) })}>Deduct those too</button></p>}
    <div className="grid">
      <label><span>Gross chit amount (₹)</span><input value={toRupees(gross)} readOnly /></label>
      <label>Bid / discount (₹)<input value={toRupees(auction.discount_bid)} disabled /></label>
      <label><span>Commission deducted (₹)</span><input value={toRupees(commission)} readOnly />
        <small>Commission is taken from the bid discount pool; it is not deducted from the prize payout again.</small></label>
      <Field label={`${monthName(auction.month_label)} instalment (₹)`} name="instalment" values={{ instalment: form.instalment ?? toRupees(monthDue) }}
        setValues={values => setForm({ ...form, instalment: values.instalment })} type="number" min={0} disabled={!dues.data}
        hint={adjusted > 0 ? `${rupees(adjusted)} more was already adjusted on Record Payment and is deducted too.` : 'Marked paid automatically when you save. Clear it if the member pays separately.'} />
      <Field label={`GST (${pct}% of commission) (₹)`} name="gst" values={form} setValues={setForm} type="number" min={0} />
      <Field label="Other deductions (₹)" name="other" values={form} setValues={setForm} type="number" />
      <Field label="Deduction details" name="deductionNotes" values={form} setValues={setForm} placeholder="e.g. documentation" />
    </div>
    <div className="calc"><table><tbody>
      <tr><td>Gross chit amount</td><td className="r">{rupees(gross)}</td></tr>
      <tr><td>− Bid / discount</td><td className="r">{rupees(auction.discount_bid)}</td></tr>
      {commission > 0 && <tr><td>− Commission</td><td className="r">{rupees(commission)}</td></tr>}
      {deductions > 0 && <tr><td>− Other deductions</td><td className="r">{rupees(deductions)}</td></tr>}
      <tr className="total"><td>Net payout</td><td className="r">{rupees(net)}</td></tr>
    </tbody></table></div>
    <div className="mode-picker" role="radiogroup" aria-label="Payment method">{PAYMENT_MODES.map(mode =>
      <button key={mode} role="radio" aria-checked={form.mode === mode} className={form.mode === mode ? 'on' : ''} onClick={() => setForm({ ...form, mode })}>{mode}</button>)}</div>
    <div className="grid">
      <Field label="Payout date" name="date" values={form} setValues={setForm} type="date" />
      {form.mode !== 'Cash' && <Field label="Bank / UPI app" name="bank" values={form} setValues={setForm} />}
      {form.mode !== 'Cash' && <Field label={form.mode === 'Cheque' ? 'Cheque number' : 'Reference / UTR'} name="ref" values={form} setValues={setForm} />}
    </div>
    <div className="grid"><TextArea label="Notes" name="notes" values={form} setValues={setForm} /></div>
    <div className="bar"><button className="pri" disabled={busy || !dues.data || Math.min(instalment, gst, other) < 0 || tooMuch || net < 0 || gross <= 0 || !form.date || form.date > todayISO()} onClick={save}>{busy ? 'Saving…' : `Save payout of ${rupees(Math.max(net, 0))}`}</button>
      <ErrorMessage>{problem}</ErrorMessage></div>
  </div>
}

function Voucher({ p }: { p: any }) {
  return <div className="voucher">
    {p.status === 'CANCELLED' && <div className="wm">CANCELLED</div>}
    <div className="voucher-head"><img src="/logo.jpg" alt="" width={56} height={56} /><div><b>{COMPANY.name}</b><small>{COMPANY.addr}</small></div></div>
    <h3>PAYOUT VOUCHER</h3>
    <div className="voucher-row"><span>Voucher No. <b>{p.voucher_no}</b></span><span>Date <b>{formatDate(p.payout_date)}</b></span></div>
    <p>Paid to Sri/Smt. <b>{p.memberships?.customers?.name}</b> ({p.memberships?.customers?.member_code}), ticket #{p.memberships?.ticket_no} of chit <b>{p.chit_groups?.series}</b>,
      prize for <b>{monthName(p.auctions?.month_label)}</b>.</p>
    <table><tbody>
      <tr><td>Gross chit amount</td><td className="r">{rupees(p.gross_amount)}</td></tr>
      <tr><td>Less: bid / discount</td><td className="r">{rupees(p.bid_discount)}</td></tr>
      {p.commission > 0 && <tr><td>Less: commission</td><td className="r">{rupees(p.commission)}</td></tr>}
      {p.other_deductions > 0 && <tr><td>Less: other deductions {p.deduction_notes ? `(${p.deduction_notes})` : ''}</td><td className="r">{rupees(p.other_deductions)}</td></tr>}
      <tr className="total"><td>Net amount paid</td><td className="r">{rupees(p.net_payout)}</td></tr>
    </tbody></table>
    <p>In words: <b>{amountInWords(p.net_payout)}</b></p>
    <p>Mode: <b>{p.mode}</b>{p.bank ? ` · ${p.bank}` : ''}{p.ref_no ? ` · Ref ${p.ref_no}` : ''}</p>
    {p.notes && <p>Note: {p.notes}</p>}
    <div className="sign"><span>Receiver's signature</span><span>For {COMPANY.name}<br />{COMPANY.manager}, Manager</span></div>
  </div>
}
