import Lean

namespace LoyaltySpec.LegacyRuleTranslation

open Lean (Json FromJson ToJson fromJson? toJson)

def basisPoints : Nat := 10000
def baseRate : Nat := 100

def basePoints (amount : Option Int) : Nat :=
  (amount.getD 0).toNat * baseRate / basisPoints

def earnPoints (amount : Option Int) (bonusBps : Option Nat) : Nat :=
  basePoints amount * bonusBps.getD basisPoints / basisPoints

def grantedPoints (calculated : Nat) (historical : Option Nat) : Nat :=
  historical.getD calculated

def available (credit : Nat) (expires : Option Int) (cutover : Int) : Nat :=
  if expires.any (cutover < ·) then credit else 0

structure Date where
  year : Nat
  month : Nat
  day : Nat
  deriving FromJson, ToJson

def leap (y : Nat) : Bool :=
  y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)

def daysInMonth (y m : Nat) : Nat :=
  match m with
  | 2 => if leap y then 29 else 28
  | 4 | 6 | 9 | 11 => 30
  | _ => 31

def supportedDate (d : Date) : Bool :=
  1970 <= d.year && d.year <= 9998 && (d.year != 9998 || d.month != 12) &&
  1 <= d.month && d.month <= 12 && 1 <= d.day && d.day <= daysInMonth d.year d.month

def inclusiveExpiry (earned : Date) : Date :=
  ⟨earned.year + 1, earned.month, daysInMonth (earned.year + 1) earned.month⟩

def exclusiveDate (earned : Date) : Date :=
  if earned.month = 12 then ⟨earned.year + 2, 1, 1⟩ else ⟨earned.year + 1, earned.month + 1, 1⟩

private def yearStart (y : Nat) : Nat :=
  let n := y - 1
  365 * n + n / 4 - n / 100 + n / 400

private def monthStart (y m : Nat) : Nat :=
  ((List.range (m - 1)).map fun i => daysInMonth y (i + 1)).sum

private def dayIndex (d : Date) : Nat :=
  yearStart d.year + monthStart d.year d.month + (d.day - 1)

def jstEpoch (d : Date) : Int :=
  ((dayIndex d : Int) - (dayIndex ⟨1970, 1, 1⟩ : Int)) * 86400 - 32400

theorem earn_points_two_stage_bounds (amount : Option Int) (bonus : Option Nat) :
    let raw := (amount.getD 0).toNat * baseRate
    let weighted := basePoints amount * bonus.getD basisPoints
    basePoints amount * basisPoints ≤ raw ∧ raw < (basePoints amount + 1) * basisPoints ∧
    earnPoints amount bonus * basisPoints ≤ weighted ∧
      weighted < (earnPoints amount bonus + 1) * basisPoints := by
  have quotient_bounds (n : Nat) : n / 10000 * 10000 ≤ n ∧ n < (n / 10000 + 1) * 10000 := by
    have h := Nat.mod_add_div n 10000
    have hm := Nat.mod_lt n (show 0 < 10000 by decide)
    omega
  exact ⟨(quotient_bounds _).1, (quotient_bounds _).2, quotient_bounds _⟩

theorem earn_points_nonpositive (amount : Option Int) (bonus : Option Nat)
    (h : amount.getD 0 ≤ 0) : earnPoints amount bonus = 0 := by
  have hz : (amount.getD 0).toNat = 0 := by omega
  rw [earnPoints, basePoints, hz]
  simp

theorem earn_points_default_bonus (amount : Option Int) : earnPoints amount none = basePoints amount := by
  simp [earnPoints, basisPoints, Nat.mul_div_cancel]

theorem historical_credit_preserved (calculated posted : Nat) :
    grantedPoints calculated (some posted) = posted := rfl

set_option maxHeartbeats 1000000 in
theorem inclusive_expiry_next_month (earned : Date) (m₁ : 1 ≤ earned.month) (m₁₂ : earned.month ≤ 12) :
    jstEpoch (exclusiveDate earned) = jstEpoch (inclusiveExpiry earned) + 86400 := by
  obtain ⟨y, m, d⟩ := earned
  simp only at m₁ m₁₂
  have h12 : m = 1 ∨ m = 2 ∨ m = 3 ∨ m = 4 ∨ m = 5 ∨ m = 6 ∨
      m = 7 ∨ m = 8 ∨ m = 9 ∨ m = 10 ∨ m = 11 ∨ m = 12 := by omega
  rcases h12 with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;>
    simp [jstEpoch, exclusiveDate, inclusiveExpiry, dayIndex, monthStart, daysInMonth,
      List.range_succ, leap, yearStart] <;> first | omega | (split <;> simp_all <;> omega)

theorem cutoff_is_exclusive (credit : Nat) (expires : Int) :
    available credit (some expires) (expires - 1) = credit ∧ available credit (some expires) expires = 0 := by
  have h : expires - 1 < expires := by omega
  simp [available, h]

structure Case where
  id : String
  amount_jpy : Option Int
  bonus_bps : Option Nat
  earned : Option Date
  historical_credit : Option Nat
  before_epoch : Int
  at_epoch : Int
  deriving FromJson

structure Report where
  id : String
  calculated_points : Nat
  inclusive_expiry : Option Date
  initial_points : Nat
  expires_epoch : Option Int
  available_before : Nat
  available_at : Nat
  deriving ToJson

def evaluate (input : Case) : Except String Report := do
  let amount := input.amount_jpy.getD 0
  let bigintMax := 9223372036854775807
  if amount < -9223372036854775808 || bigintMax < amount ||
      input.bonus_bps.any (2147483647 < ·) then
    throw s!"{input.id}: amount or bonus outside the supported Oracle credit domain"
  if input.earned.any (!supportedDate ·) || input.at_epoch < input.before_epoch then
    throw s!"{input.id}: unsupported Gregorian date or cutover order"
  let points := earnPoints input.amount_jpy input.bonus_bps
  let credit := grantedPoints points input.historical_credit
  if points > bigintMax.toNat || credit > bigintMax.toNat || (credit > 0 && input.earned.isNone) then
    throw s!"{input.id}: credit out of range or missing expiry"
  let expiry := if credit = 0 then none else input.earned.map (jstEpoch ∘ exclusiveDate)
  return ⟨input.id, points, input.earned.map inclusiveExpiry, credit, expiry,
    available credit expiry input.before_epoch, available credit expiry input.at_epoch⟩

def runReleaseModel (input : Json) : Except String Json := do
  let cases : List Case ← fromJson? input
  return toJson (← cases.mapM evaluate)

end LoyaltySpec.LegacyRuleTranslation
