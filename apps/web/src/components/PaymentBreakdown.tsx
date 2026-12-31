import { rupees } from '../chit'
import { AdjustmentAmounts, paymentLines, splitPayment } from '../lib/adjustments'

/** Live calculation of a payment, shown before it is saved. */
export default function PaymentBreakdown({ amount, adjustments, split, month, othersLabel }: {
  amount: number; adjustments: AdjustmentAmounts; split: ReturnType<typeof splitPayment>; month: string; othersLabel?: string
}) {
  const { deductions, left, applied } = paymentLines(amount, adjustments, split, month, othersLabel)
  return <table className="calc">
    <tbody>
      <tr><td>Amount received</td><td className="r num">{rupees(amount)}</td></tr>
      {deductions.map(([label, value]) => <tr key={label}><td>− {label}</td><td className="r num">− {rupees(value)}</td></tr>)}
      <tr className="calc-total"><td>Left for the instalments</td><td className="r num">{rupees(left)}</td></tr>
      {applied.map(([label, value]) => <tr key={label}><td>→ {label}</td><td className="r num">{rupees(value)}</td></tr>)}
      <tr className="calc-total"><td>Still pending after this payment</td><td className="r num">{rupees(split.stillDue)}</td></tr>
      {split.cash < amount && <>
        <tr><td>Taken from the bid prize (not cash)</td><td className="r num">{rupees(amount - split.cash)}</td></tr>
        <tr><td>Cash collected</td><td className="r num">{rupees(split.cash)}</td></tr>
      </>}
    </tbody>
  </table>
}
