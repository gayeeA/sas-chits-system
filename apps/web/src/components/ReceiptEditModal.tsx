import { useEffect, useState } from 'react'
import { monthName, PAYMENT_MODES, rupees, todayISO, toPaise, toRupees } from '../chit'
import { errorText, must, RECEIPT_SELECT, receiptAdjustments } from '../lib/data'
import { supabase } from '../supabase'
import { ConfirmModal, Modal } from './ui'
import { ErrorMessage, Field, TextArea } from './DataControls'

export default function ReceiptEditModal({
  receipt,
  onSaved,
  onCancel,
}: {
  receipt: any
  onSaved: (replacementReceipt: any) => Promise<void> | void
  onCancel: () => void
}) {
  const legacy = receipt.legacy_receipt_sources?.[0]
  const adj = receiptAdjustments(receipt)
  const [months, setMonths] = useState<string[]>(receipt.month_label ? [receipt.month_label] : [])
  const [form, setForm] = useState<any>({
    month: receipt.month_label ?? '',
    date: receipt.receipt_date ?? todayISO(),
    amount: String(toRupees(receipt.total)),
    mode: receipt.mode ?? 'Cash',
    bank: receipt.bank ?? '',
    reference: receipt.ref_no ?? '',
    refDate: receipt.ref_date ?? '',
    receivedBy: receipt.received_by ?? '',
    notes: receipt.notes ?? '',
    paperNo: legacy?.paper_receipt_no ?? '',
    paperBook: legacy?.paper_book ?? '',
    futureArrears: adj.future_arrears ? String(toRupees(adj.future_arrears)) : '',
    futureInterest: adj.future_interest ? String(toRupees(adj.future_interest)) : '',
    futurePenalty: adj.future_penalty ? String(toRupees(adj.future_penalty)) : '',
    bpAdjustment: adj.bp_adjustment ? String(toRupees(adj.bp_adjustment)) : '',
    agentCommissionAdjustment: adj.agent_commission_adjustment ? String(toRupees(adj.agent_commission_adjustment)) : '',
    reason: '',
  })
  const [confirmSummary, setConfirmSummary] = useState('')
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)

  useEffect(() => {
    supabase.from('installment_status')
      .select('month_label')
      .eq('membership_id', receipt.membership_id)
      .order('month_label')
      .then(({ data, error: loadError }) => {
        if (loadError) { setError(errorText(loadError)); return }
        const list = [...new Set([...(data ?? []).map((row: any) => row.month_label), ...(receipt.month_label ? [receipt.month_label] : [])])]
        setMonths(list)
      })
  }, [receipt.membership_id, receipt.month_label])

  const amountPaise = toPaise(form.amount)
  const adjustments = [
    toPaise(form.futureArrears || 0),
    toPaise(form.futureInterest || 0),
    toPaise(form.futurePenalty || 0),
    toPaise(form.bpAdjustment || 0),
    toPaise(form.agentCommissionAdjustment || 0),
  ]
  const valid = Boolean(
    form.month &&
    form.date &&
    form.date <= todayISO() &&
    Number.isSafeInteger(amountPaise) &&
    amountPaise > 0 &&
    adjustments.every(v => Number.isSafeInteger(v) && v >= 0) &&
    form.reason.trim()
  )

  const reviewChanges = () => {
    setError('')
    if (!valid) {
      setError('Check the amount, date, non-negative adjustments, and enter a reason for editing.')
      return
    }
    setConfirmSummary(
      `Receipt #${receipt.receipt_no} → New replacement receipt\n` +
      `Member: ${receipt.memberships?.customers?.name ?? 'Member'} (${receipt.memberships?.chit_groups?.series ?? ''} #${receipt.memberships?.ticket_no ?? ''})\n` +
      `Month: ${monthName(form.month)} · Date: ${form.date} · Mode: ${form.mode}\n` +
      `Amount: ${rupees(amountPaise)}\n` +
      `Reason: ${form.reason.trim()}`
    )
  }

  const confirmSave = async () => {
    setBusy(true)
    setError('')
    try {
      const replacementId = must(await supabase.rpc('correct_receipt', {
        p_receipt_id: receipt.id,
        p_new_amount: amountPaise,
        p_reason: form.reason.trim(),
        p_month_label: form.month,
        p_receipt_date: form.date,
        p_mode: form.mode,
        p_bank: form.mode === 'Cash' ? '' : form.bank?.trim() || '',
        p_ref_no: form.mode === 'Cash' ? '' : form.reference?.trim() || '',
        p_ref_date: form.mode === 'Cheque' ? form.refDate || null : null,
        p_received_by: form.receivedBy?.trim() || '',
        p_notes: form.notes?.trim() || '',
        p_paper_receipt_no: form.paperNo?.trim() ?? '',
        p_paper_book: form.paperBook?.trim() ?? '',
        p_future_arrears: adjustments[0],
        p_future_interest: adjustments[1],
        p_future_penalty: adjustments[2],
        p_bp_adjustment: adjustments[3],
        p_agent_commission_adjustment: adjustments[4],
      })) as string
      const replacement = must(await supabase.from('receipts').select(RECEIPT_SELECT).eq('id', replacementId).single())
      setConfirmSummary('')
      await onSaved(replacement)
    } catch (e) {
      setError(errorText(e))
    } finally {
      setBusy(false)
    }
  }

  return <>
    <Modal title={`Edit receipt #${receipt.receipt_no}`} wide onClose={() => { if (!busy && !confirmSummary) onCancel() }}>
      <div className="form">
        <p className="muted small">
          Editing cancels receipt #{receipt.receipt_no} (reversing its previous allocations for audit) and issues a corrected replacement receipt.
        </p>
        <div className="grid">
          <label><span>Instalment month *</span>
            <select value={form.month} onChange={e => setForm({ ...form, month: e.target.value })}>
              <option value="">Select month…</option>
              {months.map(m => <option key={m} value={m}>{monthName(m)}</option>)}
            </select>
          </label>
          <Field label="Receipt date *" name="date" values={form} setValues={setForm} type="date" required max={todayISO() as any} />
          <Field label="Amount received (₹) *" name="amount" values={form} setValues={setForm} type="number" required min={0.01} step="0.01" />
          <label><span>Payment method</span>
            <select value={form.mode} onChange={e => setForm({ ...form, mode: e.target.value })}>
              {PAYMENT_MODES.map(m => <option key={m}>{m}</option>)}
            </select>
          </label>
          {form.mode !== 'Cash' && <Field label={form.mode === 'UPI' ? 'UPI app' : 'Bank'} name="bank" values={form} setValues={setForm} />}
          {form.mode !== 'Cash' && <Field label={form.mode === 'Cheque' ? 'Cheque number' : 'Transaction / UTR reference'} name="reference" values={form} setValues={setForm} />}
          {form.mode === 'Cheque' && <Field label="Cheque date" name="refDate" values={form} setValues={setForm} type="date" />}
          <Field label="Collected / received by" name="receivedBy" values={form} setValues={setForm} />
          <Field label="Paper receipt number" name="paperNo" values={form} setValues={setForm} placeholder="Optional" />
          <Field label="Receipt book / series" name="paperBook" values={form} setValues={setForm} placeholder="Optional" />
          <Field label="Future arrears (₹)" name="futureArrears" values={form} setValues={setForm} type="number" min={0} step="0.01" placeholder="0" />
          <Field label="Future interest (₹)" name="futureInterest" values={form} setValues={setForm} type="number" min={0} step="0.01" placeholder="0" />
          <Field label="Future penalty (₹)" name="futurePenalty" values={form} setValues={setForm} type="number" min={0} step="0.01" placeholder="0" />
          <Field label="BP adjustment (₹)" name="bpAdjustment" values={form} setValues={setForm} type="number" min={0} step="0.01" placeholder="0" />
          <Field label="Agent commission adjustment (₹)" name="agentCommissionAdjustment" values={form} setValues={setForm} type="number" min={0} step="0.01" placeholder="0" />
        </div>
        <TextArea label="Notes" name="notes" values={form} setValues={setForm} />
        <Field label="Reason for editing *" name="reason" values={form} setValues={setForm} required placeholder="e.g. Wrong amount or adjustment entered" />
        <div className="bar">
          <button className="pri" disabled={!valid || busy} onClick={reviewChanges}>Save changes</button>
          <button disabled={busy} onClick={onCancel}>Cancel</button>
          <ErrorMessage>{error}</ErrorMessage>
        </div>
      </div>
    </Modal>
    {!!confirmSummary && <ConfirmModal title="Confirm receipt edit" message={<>
      <p style={{ whiteSpace: 'pre-line' }}>{confirmSummary}</p>
      <p>The original receipt will be marked CANCELLED and a new corrected receipt will be created. Continue?</p>
    </>} confirmLabel="Save corrected receipt" busy={busy} error={error}
      onCancel={() => { if (!busy) setConfirmSummary('') }}
      onConfirm={() => { void confirmSave() }} />}
  </>
}
