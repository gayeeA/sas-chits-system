import { ADJUSTMENT_FIELDS } from '../lib/adjustments'
import { Field } from './DataControls'

/** The receipt adjustment inputs; render inside a `.grid`. */
export default function AdjustmentFields({ values, setValues }: { values: any; setValues: (values: any) => void }) {
  return <>
    {ADJUSTMENT_FIELDS.map(([name, label, hint]) =>
      <Field key={name} label={label} name={name} values={values} setValues={setValues} type="number" min={0} step="0.01" placeholder="0" hint={hint || undefined} />)}
    {Number(values.othersAdjustment) > 0 &&
      <Field label="What is “Others” for?" name="othersDescription" values={values} setValues={setValues} placeholder="e.g. GST" />}
  </>
}
