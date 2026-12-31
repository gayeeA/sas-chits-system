import { describe, expect, it } from 'vitest'
import { adjustmentAmounts, adjustmentProblem, adjustmentRpcArgs, paymentLines, splitPayment } from './adjustments'

const none = adjustmentAmounts({})
describe('splitPayment', () => {
  it('takes the penalty out of the amount received and leaves nothing for the future', () => {
    const r = splitPayment({ amount: 2000000, adjustments: { ...none, penalty: 500000 }, oldDue: 0, currentDue: 1500000 })
    expect(r).toMatchObject({ current: 1500000, penalty: 500000, future: 0, stillDue: 0 })
  })
  it('keeps extra money for the future when nothing else is entered', () => {
    expect(splitPayment({ amount: 2000000, adjustments: none, oldDue: 0, currentDue: 1500000 })).toMatchObject({ current: 1500000, future: 500000 })
  })
  it('pays oldest first: earlier months, the chosen month, then later overdue months', () => {
    expect(splitPayment({ amount: 2500000, adjustments: none, oldDue: 1000000, currentDue: 1000000, laterDue: 1000000 }))
      .toMatchObject({ arrears: 1500000, current: 1000000, stillDue: 500000 })
  })
  it('pays the chosen month first from the bid prize and counts no cash', () => {
    expect(splitPayment({ amount: 2125000, adjustments: { ...none, bp: 2125000 }, oldDue: 2125000, currentDue: 2125000 }))
      .toMatchObject({ current: 2125000, arrears: 0, cash: 0, stillDue: 2125000 })
  })
  it('gives entered arrears to old dues and the rest to the chosen month', () => {
    expect(splitPayment({ amount: 2000000, adjustments: { ...none, arrears: 500000 }, oldDue: 1500000, currentDue: 1500000 }))
      .toMatchObject({ arrears: 500000, current: 1500000 })
  })
})
describe('adjustment entry', () => {
  it('refuses adjustments above the amount received', () => {
    expect(adjustmentProblem(100000, { ...none, penalty: 200000 })).toMatch(/more than/)
    expect(adjustmentProblem(100000, { ...none, penalty: 100000 })).toBe('')
  })
  it('sends the others description only with an amount', () => {
    expect(adjustmentRpcArgs({ othersDescription: 'GST' }).p_others_description).toBe('')
    expect(adjustmentRpcArgs({ othersAdjustment: '9000', othersDescription: ' GST ' })).toMatchObject({ p_others_adjustment: 900000, p_others_description: 'GST' })
  })
})
describe('paymentLines', () => {
  it('shows each deduction, what is left, and where it goes', () => {
    const a = { ...none, penalty: 500000, others: 100000 }
    const split = splitPayment({ amount: 2500000, adjustments: a, oldDue: 200000, currentDue: 1500000 })
    expect(paymentLines(2500000, a, split, 'Dec 2026', 'GST')).toEqual({
      deductions: [['Penalty', 500000], ['GST', 100000]],
      left: 1900000,
      applied: [['Previous dues (arrears)', 200000], ['Dec 2026 instalment', 1500000], ['Extra money, kept as Future', 200000]],
    })
  })
  it('always accounts for the whole amount received', () => {
    for (const a of [none, { ...none, bp: 300000 }, { ...none, arrears: 100000, future: 50000 }, { ...none, interest: 70000, commission: 30000 }]) {
      const split = splitPayment({ amount: 900000, adjustments: a, oldDue: 250000, currentDue: 300000, laterDue: 50000, autoPenalty: 20000 })
      const { left, applied } = paymentLines(900000, a, split, 'Dec 2026')
      expect(applied.reduce((sum, [, value]) => sum + value, 0)).toBe(left)
    }
  })
})
