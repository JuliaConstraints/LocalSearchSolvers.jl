"""
Constraint and variable cost-delta buffers initialized to zero with the input dictionaries' ids. The mutable dictionaries are owned even though the container itself is immutable.
"""
struct Fluct
    cons::Dictionary{Int, Float64}
    vars::Dictionary{Int, Float64}
    Fluct(cons, vars) = new(zeros(cons), zeros(vars))
end

"""
Set both fluctuation dictionaries to zero in place, preserving their keys.
"""
function reset!(fluct)
    zeros! = d -> foreach(k -> set!(d, k, 0.0), keys(d))
    zeros!(fluct.cons)
    return zeros!(fluct.vars)
end

"""
Copy source constraint and variable costs into the corresponding fluctuation buffers by id. Missing buffer keys follow `Dictionaries.set!` semantics.
"""
function copy_to!(fluct, cons, vars)
    foreach(k -> set!(fluct.cons, k, cons[k]), keys(cons))
    return foreach(k -> set!(fluct.vars, k, vars[k]), keys(vars))
end

"""
Copy the fluctuation buffers into the supplied constraint and variable dictionaries using those dictionaries' keys.
"""
function copy_from!(fluct, cons, vars)
    foreach(k -> set!(cons, k, fluct.cons[k]), keys(cons))
    return foreach(k -> set!(vars, k, fluct.vars[k]), keys(vars))
end
