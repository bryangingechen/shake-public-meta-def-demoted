module

public import Dep
import Mid

meta section

private def priv (n : Nat) : Nat := helper n

public def pub (n : Nat) : Nat := priv n

end
