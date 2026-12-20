import Lake
open Lake DSL

package «loyalty-spec» where
  -- Formal verification and differential testing oracle for the Loyalty Ledger

@[default_target]
lean_lib «LoyaltySpec» where
  -- Core specification and machine-checked theorems
  roots := #[`LoyaltySpec, `LoyaltySpec.ReleaseProofs]

@[default_target]
lean_exe «loyalty-oracle» where
  root := `LoyaltySpec.OracleMain
  supportInterpreter := true
  moreLinkArgs := if System.Platform.isOSX then #["-Wl,-no_data_const"] else #[]
