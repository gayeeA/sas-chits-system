import { toPaise, toRupees } from '../chit'

/** Form names of the receipt adjustments, in the order they are shown. */
export const ADJUSTMENT_FIELDS = [
  ['futureAdjustment', 'Future (₹)', 'Kept for next months'],
  ['futureArrears', 'Arrears (₹)', 'Paid to old dues'],
  ['futurePenalty', 'Penalty (₹)', ''],
  ['futureInterest', 'Interest (₹)', ''],
  ['bpAdjustment', 'BP adjustment (₹)', 'Taken from the bid prize, not cash'],
  ['agentCommissionAdjustment', 'Agent commission (₹)', ''],
  ['othersAdjustment', 'Others (₹)', 'GST or any extra charge'],
] as const

export type AdjustmentAmounts = {
  future: number; arrears: number; penalty: number; interest: number; bp: number; commission: number; others: number
}

export function adjustmentAmounts(form: any): AdjustmentAmounts {
  return {
    future: toPaise(form.futureAdjustment || 0),
    arrears: toPaise(form.futureArrears || 0),
    penalty: toPaise(form.futurePenalty || 0),
    interest: toPaise(form.futureInterest || 0),
    bp: toPaise(form.bpAdjustment || 0),
    commission: toPaise(form.agentCommissionAdjustment || 0),
    others: toPaise(form.othersAdjustment || 0),
  }
}

/** Why these adjustments cannot be saved with this amount, or '' when they are fine. */
export function adjustmentProblem(amount: number, a: AdjustmentAmounts): string {
  const values = Object.values(a)
  if (values.some(v => !Number.isSafeInteger(v) || v < 0)) return 'Adjustment amounts cannot be negative.'
  if (values.reduce((s, v) => s + v, 0) > amount) return 'The adjustments add up to more than the amount received.'
  return ''
}

export function adjustmentRpcArgs(form: any) {
  const a = adjustmentAmounts(form)
  return {
    p_future_arrears: a.arrears,
    p_future_interest: a.interest,
    p_future_penalty: a.penalty,
    p_bp_adjustment: a.bp,
    p_agent_commission_adjustment: a.commission,
    p_future_adjustment: a.future,
    p_others_adjustment: a.others,
    p_others_description: a.others > 0 ? form.othersDescription?.trim() || '' : '',
  }
}

export function adjustmentFormValues(receipt: any) {
  const legacy = receipt?.legacy_receipt_sources?.[0]
  const text = (key: string) => {
    const paise = Number(receipt?.[key] ?? legacy?.[key] ?? 0) || 0
    return paise ? String(toRupees(paise)) : ''
  }
  return {
    futureAdjustment: text('future_adjustment'),
    futureArrears: text('future_arrears'),
    futurePenalty: text('future_penalty'),
    futureInterest: text('future_interest'),
    bpAdjustment: text('bp_adjustment'),
    agentCommissionAdjustment: text('agent_commission_adjustment'),
    othersAdjustment: text('others_adjustment'),
    othersDescription: receipt?.others_description ?? '',
  }
}

/**
 * Preview of how record_payment (migration 030) splits a payment.
 * `oldDue` is owed for months before the chosen month, `laterDue` for overdue months after it.
 */
export function splitPayment({ amount, adjustments: a, oldDue, currentDue, laterDue = 0, autoPenalty = 0 }: {
  amount: number; adjustments: AdjustmentAmounts; oldDue: number; currentDue: number; laterDue?: number; autoPenalty?: number
}) {
  let left = amount - a.interest - a.penalty - a.commission - a.others - a.future
  const take = (limit: number) => { const part = Math.max(0, Math.min(left, limit)); left -= part; return part }
  const allArrears = oldDue + laterDue
  let current = take(Math.min(a.bp, currentDue))
  let arrears = take(Math.min(a.arrears, allArrears))
  if (!a.arrears) arrears += take(oldDue)
  current += take(currentDue - current)
  arrears += take(allArrears - arrears)
  const penalty = a.penalty + (a.penalty ? 0 : take(autoPenalty))
  return {
    current, arrears, penalty, interest: a.interest, commission: a.commission, others: a.others,
    future: a.future + Math.max(left, 0), cash: amount - a.bp,
    stillDue: allArrears + currentDue - current - arrears,
  }
}

/** The step-by-step calculation shown before saving; zero lines are left out. */
export function paymentLines(amount: number, a: AdjustmentAmounts, split: ReturnType<typeof splitPayment>, month: string, othersLabel?: string) {
  const shown = (rows: Array<[string, number]>) => rows.filter(([, value]) => value > 0)
  const deductions = shown([['Penalty', a.penalty], ['Interest', a.interest], ['Agent commission', a.commission],
    [othersLabel?.trim() || 'Others', a.others], ['Future (entered)', a.future]])
  return {
    deductions,
    left: amount - deductions.reduce((sum, [, value]) => sum + value, 0),
    applied: shown([['Previous dues (arrears)', split.arrears], [`${month} instalment`, split.current],
      ['Late penalty (automatic)', split.penalty - a.penalty], ['Extra money, kept as Future', split.future - a.future]]),
  }
}
