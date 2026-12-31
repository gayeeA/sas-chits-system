import { toPaise, toRupees } from './chit'

/** Receipt adjustment inputs, in the order they are shown. */
export const ADJUSTMENT_FIELDS: Array<[string, string]> = [
  ['Future (₹)', 'futureAdjustment'],
  ['Arrears (₹)', 'futureArrears'],
  ['Penalty (₹)', 'futurePenalty'],
  ['Interest (₹)', 'futureInterest'],
  ['BP adjustment – from bid prize (₹)', 'bpAdjustment'],
  ['Agent commission (₹)', 'agentCommissionAdjustment'],
  ['Others – GST / extra (₹)', 'othersAdjustment'],
]

export function adjustmentArgs(form: any) {
  const others = toPaise(form.othersAdjustment || 0)
  return {
    p_future_arrears: toPaise(form.futureArrears || 0),
    p_future_interest: toPaise(form.futureInterest || 0),
    p_future_penalty: toPaise(form.futurePenalty || 0),
    p_bp_adjustment: toPaise(form.bpAdjustment || 0),
    p_agent_commission_adjustment: toPaise(form.agentCommissionAdjustment || 0),
    p_future_adjustment: toPaise(form.futureAdjustment || 0),
    p_others_adjustment: others,
    p_others_description: others > 0 ? form.othersDescription?.trim() || '' : '',
  }
}

/** Why these adjustments cannot be saved with this amount, or '' when they are fine. */
export function adjustmentProblem(amount: number, form: any): string {
  const { p_others_description: _, ...amounts } = adjustmentArgs(form)
  const values = Object.values(amounts)
  if (values.some(v => !Number.isSafeInteger(v) || v < 0)) return 'Adjustment amounts cannot be negative.'
  if (values.reduce((s, v) => s + v, 0) > amount) return 'The adjustments add up to more than the amount received.'
  return ''
}

export function adjustmentFormValues(receipt: any): Record<string, string> {
  const legacy = receipt?.legacy_receipt_sources?.[0]
  const text = (key: string) => {
    const paise = Number(receipt?.[key] ?? legacy?.[key] ?? 0) || 0
    return paise > 0 ? String(toRupees(paise)) : ''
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

// Same calculation as apps/web/src/lib/adjustments.ts; change both together.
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
