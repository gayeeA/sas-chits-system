import { useEffect, useState } from 'react'
import { auctionCalc, rupees, toPaise, toRupees } from '../chit'
import { errorText, fetchAll, must, useAsync } from '../lib/data'
import { supabase } from '../supabase'
import { ConfirmModal, Loading, Modal, Money } from './ui'
import { ErrorMessage, Field, SelectField, TextArea } from './DataControls'

export default function AuctionEditModal({ auction, group, onSaved, onCancel }: {
  auction: any
  group: any
  onSaved: () => Promise<void>
  onCancel: () => void
}) {
  const [form, setForm] = useState<any>({
    winner: auction.winner_membership ?? '',
    discount: String(toRupees(auction.discount_bid)),
    dividend: String(toRupees(auction.dividend)),
    auctionDate: auction.auction_date ?? '',
    notes: auction.notes ?? '',
  })
  const [bids, setBids] = useState<Record<string, string>>({})
  const [confirmSummary, setConfirmSummary] = useState('')
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)

  const tickets = useAsync(() => fetchAll(() => supabase.from('memberships')
    .select('id,ticket_no,status,customers(name)')
    .eq('group_id', group.id)
    .order('ticket_no')), [group.id])
  const auctionBids = useAsync(() => fetchAll(() => supabase.from('auction_bids')
    .select('membership_id,bid_amount')
    .eq('auction_id', auction.id)), [auction.id])
  const installments = useAsync(() => fetchAll(() => supabase.from('installment_status')
    .select('membership_id,month_label,due_date,gross,dividend,amount_due,recorded_paid,credit_applied,credit_applied_from,balance,overpayment,rule_config')
    .eq('group_id', group.id)
    .order('month_label')), [group.id, auction.month_label])

  const advances = useAsync(() => fetchAll(() => supabase.from('payment_allocations')
    .select('id,amount,receipts!inner(membership_id,month_label,status,receipt_no,receipt_date,memberships!inner(group_id))')
    .eq('allocation_type', 'ADVANCE').eq('receipts.status', 'ACTIVE').eq('receipts.memberships.group_id', group.id)), [group.id])

  useEffect(() => {
    if (auctionBids.data) {
      setBids(Object.fromEntries(auctionBids.data.map((bid: any) => [bid.membership_id, String(toRupees(bid.bid_amount))])))
    }
  }, [auctionBids.data])

  const eligible = (tickets.data ?? []).filter((ticket: any) =>
    ticket.status === 'ACTIVE' || ticket.id === auction.winner_membership)
  const discount = toPaise(form.discount)
  const dividend = toPaise(form.dividend)
  const financialInputsChanged = (form.winner || null) !== auction.winner_membership || discount !== Number(auction.discount_bid) || dividend !== Number(auction.dividend)
  const ticketCount = Number(group.member_count) || 0
  const commissionConfigured = group.commission_pct != null && ticketCount > 0
  const calc = auctionCalc({
    chitValue: group.chit_value,
    discount,
    commissionPct: Number(group.commission_pct) || 0,
    ticketCount,
  })
  const commission = financialInputsChanged
    ? (form.winner ? calc.commission : 0)
    : Number(auction.commission)
  const prize = financialInputsChanged
    ? (form.winner ? calc.prizeAmount : null)
    : auction.prize_amount
  const bidList = Object.entries(bids)
    .filter(([, amount]) => Number(amount) > 0)
    .map(([membership_id, amount]) => ({ membership_id, bid: toPaise(amount) }))
  const sortedBids = (rows: { membership_id: string; bid: number }[]) =>
    [...rows].sort((a, b) => a.membership_id.localeCompare(b.membership_id))
  const currentBids = (auctionBids.data ?? []).map((bid: any) => ({
    membership_id: bid.membership_id,
    bid: Number(bid.bid_amount),
  }))
  const bidsChanged = auctionBids.data && JSON.stringify(sortedBids(currentBids)) !== JSON.stringify(sortedBids(bidList))
  const auctionTermsChanged = financialInputsChanged || !!bidsChanged
  const memberInstallments = (membershipId: string) => (installments.data ?? [])
    .filter((row: any) => row.membership_id === membershipId)
    .sort((a: any, b: any) => a.month_label.localeCompare(b.month_label))
  const installmentByMembership = new Map((tickets.data ?? []).map((ticket: any) => [
    ticket.id,
    memberInstallments(ticket.id).find((row: any) => row.month_label === auction.month_label),
  ]))
  // Mirrors the database: a ticket whose installment changes has all of its
  // credit recalculated from scratch; other tickets keep their credit and any
  // unused overpayment is applied, oldest month first, to later unpaid months.
  const previewRows = (tickets.data ?? []).map((ticket: any) => {
    const installment: any = installmentByMembership.get(ticket.id)
    const gross = Number(installment?.gross ?? group.gross_installment)
    const recordedPaid = Number(installment?.recorded_paid ?? 0)
    const fullGrossPrize = form.winner === ticket.id &&
      installment?.rule_config?.prized_member_instalment === 'full_gross'
    const newDividend = fullGrossPrize ? 0 : dividend
    const net = Math.max(gross - newDividend, 0)
    const termsChanged = auctionTermsChanged && (Number(installment?.dividend ?? 0) !== newDividend ||
      Number(installment?.amount_due ?? 0) !== net)
    const creditBefore = Number(installment?.credit_applied ?? 0)
    const rows = memberInstallments(ticket.id).map((row: any) => ({
      month: row.month_label as string,
      net: row.month_label === auction.month_label ? net : Number(row.amount_due) || 0,
      paid: Number(row.recorded_paid) || 0,
      appliedTo: termsChanged ? 0 : Number(row.credit_applied) || 0,
      appliedFrom: termsChanged ? 0 : Number(row.credit_applied_from) || 0,
    }))
    const carriedForward = new Map<string, number>()
    if (auctionTermsChanged) {
      for (const source of rows) {
        let available = Math.max(source.paid - source.net - source.appliedFrom, 0)
        for (const target of rows) {
          if (!available) break
          if (target.month <= source.month) continue
          const applied = Math.min(available, Math.max(target.net - target.paid - target.appliedTo, 0))
          if (applied > 0) {
            target.appliedTo += applied
            source.appliedFrom += applied
            available -= applied
            if (source.month === auction.month_label) {
              carriedForward.set(target.month, (carriedForward.get(target.month) ?? 0) + applied)
            }
          }
        }
      }
    }
    // Advance credit kept on receipts pays the months after the receipt's month.
    if (termsChanged) {
      const ticketAdvances = (advances.data ?? []).filter((row: any) => row.receipts.membership_id === ticket.id)
        .sort((a: any, b: any) => a.receipts.receipt_date.localeCompare(b.receipts.receipt_date) || a.receipts.receipt_no - b.receipts.receipt_no)
      for (const advance of ticketAdvances) {
        let available = Number(advance.amount)
        for (const target of rows) {
          if (target.month <= (advance.receipts.month_label ?? '')) continue
          const applied = Math.min(available, Math.max(target.net - target.paid - target.appliedTo, 0))
          target.appliedTo += applied
          available -= applied
        }
      }
    }
    const current = rows.find(row => row.month === auction.month_label)
    return {
      ticketNo: ticket.ticket_no,
      gross,
      dividend: newDividend,
      net,
      recordedPaid,
      termsChanged,
      creditBefore,
      creditAfter: current?.appliedTo ?? 0,
      remaining: current ? Math.max(current.net - current.paid - current.appliedTo, 0) : 0,
      carriedForward: [...carriedForward].map(([month, amount]) => ({ month, amount })),
      credit: rows.reduce((sum, row) => sum + Math.max(row.paid - row.net - row.appliedFrom, 0), 0),
    }
  })
  const previewReady = tickets.data && installments.data && advances.data &&
    previewRows.length === tickets.data.length &&
    tickets.data.every((ticket: any) => installmentByMembership.get(ticket.id))
  const valid = tickets.data && auctionBids.data && previewReady && discount >= 0 && discount <= group.chit_value &&
    (!financialInputsChanged || commissionConfigured) &&
    (form.winner || (discount === 0 && commission === 0 && dividend === 0 && prize == null && bidList.length === 0)) &&
    bidList.every(bid => bid.bid <= group.chit_value) &&
    (form.winner ? dividend <= group.gross_installment : dividend === 0)

  const save = () => {
    setError('')
    const winner = eligible.find((ticket: any) => ticket.id === form.winner)
    setConfirmSummary(`Winner: ${winner ? `#${winner.ticket_no} ${winner.customers?.name}` : 'No winner (sealing period)'}\n` +
      `Bid/discount: ${rupees(discount)}\nDividend per ticket: ${rupees(dividend)}\n` +
      `Foreman commission: ${rupees(commission)}\nPrize amount: ${prize == null ? '—' : rupees(prize)}\n` +
      `Remaining across tickets: ${rupees(previewRows.reduce((sum, row) => sum + row.remaining, 0))}\n` +
      `Tickets recalculated: ${previewRows.filter(row => row.termsChanged).length}\n` +
      `Overpayment moved to later months: ${rupees(previewRows.reduce((sum, row) => sum + row.carriedForward.reduce((total, app) => total + app.amount, 0), 0))}\n` +
      `Unapplied advance credit: ${rupees(previewRows.reduce((sum, row) => sum + row.credit, 0))}`)
  }

  const confirmSave = async () => {
    setBusy(true)
    setError('')
    try {
      must(await supabase.rpc('update_auction_full', {
        p_auction_id: auction.id,
        p_winner: form.winner || null,
        p_bid: discount,
        p_div: dividend,
        p_auction_date: form.auctionDate || null,
        p_commission: commission,
        p_prize: prize,
        p_bids: bidList,
        p_notes: form.notes || null,
      }))
      setConfirmSummary('')
      await onSaved()
    } catch (e) {
      setError(errorText(e))
    } finally {
      setBusy(false)
    }
  }

  return <>
    <Modal title={`Edit auction · ${group.series}`} wide onClose={() => { if (!busy && !confirmSummary) onCancel() }}>
      <div className="form">
        <p className="muted small">Month: {auction.month_label}. Saving recalculates every ticket's installment from the corrected dividend, including paid installments, and the auction can be corrected again at any time. Receipts and payment allocations remain unchanged; any amount paid above the revised installment becomes credit for that ticket's later unpaid months, and credit moved by an earlier correction is recalculated.</p>
        {(tickets.error || auctionBids.error) && <ErrorMessage>{tickets.error || auctionBids.error}</ErrorMessage>}
        {(installments.error || advances.error) && <ErrorMessage>{installments.error || advances.error}</ErrorMessage>}
        <Loading show={tickets.loading || auctionBids.loading || installments.loading} />
        {tickets.data && auctionBids.data && <>
          <div className="grid">
            <SelectField label="Winner" name="winner" values={form} setValues={setForm}
              options={eligible.map((ticket: any) => [ticket.id, `#${ticket.ticket_no} ${ticket.customers?.name ?? ''}`])} />
            <Field label="Auction date" name="auctionDate" values={form} setValues={setForm} type="date" />
            <Field label="Winning bid / discount (₹)" name="discount" values={form} setValues={setForm} type="number" min={0} />
            <Field label="Dividend per ticket (₹)" name="dividend" values={form} setValues={setForm} type="number" min={0} max={toRupees(group.gross_installment)} step="0.01" />
            <label><span>Foreman commission</span><input value={rupees(commission)} readOnly /></label>
            <label><span>Prize amount</span><input value={prize == null ? '—' : rupees(prize)} readOnly /></label>
          </div>
          <section className="card">
            <h3>Installment recalculation preview</h3>
            {!previewReady
              ? <p className="muted small">Could not load every ticket's installment and payment total. Saving is disabled until the preview is complete.</p>
              : <div className="table-wrap"><table>
                <thead><tr><th>Ticket</th><th className="r">Gross</th><th className="r">Dividend</th><th className="r">Net payable</th><th className="r">Recorded paid</th><th className="r">Credit applied (now → after)</th><th className="r">Remaining</th><th>Overpayment moves to</th><th className="r">Credit left</th></tr></thead>
                <tbody>{previewRows.map(row => <tr key={row.ticketNo}>
                  <td>#{row.ticketNo}{row.termsChanged && <div className="muted small">recalculated</div>}</td>
                  <td className="r"><Money value={row.gross} /></td>
                  <td className="r"><Money value={row.dividend} /></td>
                  <td className="r"><Money value={row.net} /></td>
                  <td className="r"><Money value={row.recordedPaid} /></td>
                  <td className="r">{row.creditBefore === row.creditAfter
                    ? <Money value={row.creditAfter} />
                    : <><Money value={row.creditBefore} /> → <Money value={row.creditAfter} /></>}</td>
                  <td className="r"><Money value={row.remaining} /></td>
                  <td>{row.carriedForward.map(app => `${app.month}: ${rupees(app.amount)}`).join(', ') || '—'}</td>
                  <td className="r"><Money value={row.credit} /></td>
                </tr>)}</tbody>
              </table></div>}
          </section>
          {!commissionConfigured && <p className="warn-text">The registered ticket count and commission rate must be configured before changing auction financial terms.</p>}
          {form.winner && <>
            <h3>Bids</h3>
            <div className="bid-grid">{eligible.map((ticket: any) => <label key={ticket.id}>
              #{ticket.ticket_no} {ticket.customers?.name}
              <input type="number" min={0} max={toRupees(group.chit_value)} inputMode="decimal" placeholder="Bid ₹"
                value={bids[ticket.id] ?? ''}
                onChange={event => setBids(current => ({ ...current, [ticket.id]: event.target.value }))} />
            </label>)}</div>
          </>}
          <TextArea label="Notes" name="notes" values={form} setValues={setForm} />
          <div className="bar">
            <button className="pri" disabled={!valid || busy} onClick={save}>Save changes</button>
            <button disabled={busy} onClick={onCancel}>Cancel</button>
            <ErrorMessage>{error}</ErrorMessage>
          </div>
        </>}
      </div>
    </Modal>
    {!!confirmSummary && <ConfirmModal title="Confirm auction changes" message={<>
      <p style={{ whiteSpace: 'pre-line' }}>{confirmSummary}</p>
      <p>Saving updates this auction, recalculates this month's instalments for every ticket and moves any overpayment to later months as credit. Continue?</p>
    </>} confirmLabel="Save changes" busy={busy} error={error}
      onCancel={() => { if (!busy) setConfirmSummary('') }}
      onConfirm={() => { void confirmSave() }} />}
  </>
}
