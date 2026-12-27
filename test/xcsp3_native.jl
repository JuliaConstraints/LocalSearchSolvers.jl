module XCSP3NativeTests

using Test, XCSP3, LocalSearchSolvers

const LS = LocalSearchSolvers
include(pkgdir(XCSP3, "perf", "variant_cases.jl"))

function assignment_dict(names, values)
    return Dict(name => value for (name, value) in zip(names, values))
end

@testset "native semantic constraint API" begin
    @testset "all_different omits empty vals and preserves repetitions" begin
        m = LS.model()
        x = LS.variable!(m, LS.arbitrary_domain([0, 1]))
        y = LS.variable!(m, LS.arbitrary_domain([0, 1]))
        plain = LS.constraint!(m, :all_different, [x, y]; vals = Int[])
        @test LS.get_vars_from_cons(m, plain) == [x, y]
        @test LS.compute_costs(m, [0, 1], nothing) == 0.0
        @test LS.compute_costs(m, [0, 0], nothing) == 1.0

        repeated = LS.model()
        x = LS.variable!(repeated, LS.arbitrary_domain([0, 1]))
        y = LS.variable!(repeated, LS.arbitrary_domain([0, 1]))
        c = LS.constraint!(repeated, :all_different, [x, y, x]; vals = [0])
        @test LS.get_vars_from_cons(repeated, c) == [x, y, x]
        @test LS.compute_costs(repeated, [0, 1], nothing) == 0.0
        @test LS.compute_costs(repeated, [1, 1], nothing) == 1.0
    end

    @testset "sum binds op val and optional coefficients" begin
        m = LS.model()
        x = LS.variable!(m, LS.arbitrary_domain([0, 1, 2]))
        y = LS.variable!(m, LS.arbitrary_domain([0, 1, 2]))
        c = LS.constraint!(m, :sum, [x, y, x]; op = (==), val = 4,
            pair_vars = [1, 1, 1])
        @test LS.get_vars_from_cons(m, c) == [x, y, x]
        @test LS.compute_costs(m, [1, 2], nothing) == 0.0
        @test LS.compute_costs(m, [0, 0], nothing) == 1.0

        unweighted = LS.model()
        x = LS.variable!(unweighted, LS.arbitrary_domain([0, 1]))
        y = LS.variable!(unweighted, LS.arbitrary_domain([0, 1]))
        LS.constraint!(unweighted, :sum, [x, y]; op = (<=), val = 1,
            pair_vars = Int[])
        @test LS.compute_costs(unweighted, [0, 1], nothing) == 0.0
        @test LS.compute_costs(unweighted, [1, 1], nothing) == 1.0
    end

    @testset "model retains penalty selection options" begin
        library = LS.Constraints.PenaltyLibrary()
        policy = Returns(nothing)
        m = LS.model(; penalties = library, penalty_policy = policy)
        @test m.penalties === library
        @test m.penalty_policy === policy
    end
end

function objective_instance(objectives)
    variables = [
        XCSP3.IntegerVariable("x", [0, 1, 2]),
        XCSP3.IntegerVariable("y", [0, 1, 2])
    ]
    return XCSP3.Instance(; type = "COP", variables, objectives)
end

@testset "XCSP3 objectives" begin
    minimize = XCSP3.MinimizeObjective(; id = "total", type = XCSP3.Sum,
        variables = ["x", "y"], coefficients = [1, 2])
    m = LS.model(objective_instance([minimize]))
    @test LS.length_objs(m) == 1
    @test LS.sense(m) == 1
    @test LS.get_objective(m, 1).name == "total"
    @test LS.compute_objective(m, [1, 2]) == 5.0

    maximize = XCSP3.MaximizeObjective(; id = "total", type = XCSP3.Sum,
        variables = ["x", "y"], coefficients = [1, 2])
    m = LS.model(objective_instance([maximize]))
    @test LS.sense(m) == -1
    @test LS.compute_objective(m, [1, 2]) == 5.0

    first = XCSP3.MinimizeObjective(; id = "first", type = XCSP3.Sum,
        variables = ["x"], coefficients = [1])
    second = XCSP3.MinimizeObjective(; id = "second", type = XCSP3.Sum,
        variables = ["y"], coefficients = [2])
    m = LS.model(objective_instance([first, second]))
    @test LS.length_objs(m) == 2
    @test [LS.get_objective(m, i).name for i in 1:2] == ["first", "second"]
    @test LS.compute_objective(m, [1, 2]; objective = 1) == 1.0
    @test LS.compute_objective(m, [1, 2]; objective = 2) == 4.0

    mixed = XCSP3.Instance(; type = "COP",
        variables = [XCSP3.IntegerVariable("x", [0, 1])],
        objectives = [minimize,
            XCSP3.MaximizeObjective(; type = XCSP3.Sum,
                variables = ["x"], coefficients = [1])])
    @test_throws ArgumentError LS.model(mixed)
end

function test_core_variants()
    cases = variant_cases()
    checked = Ref(0)
    @test length(cases) == 90
    @testset "90 Core variants by assignment" begin
        for case in cases
            @testset "$(case.family)/$(case.variant)" begin
                instance = XCSP3.parse_instance(case.xml)
                plan = XCSP3.prepare_finite_integer_verifier(instance;
                    max_assignments = 100_000)
                m = LS.model(instance; max_assignments = 100_000)
                @test LS.length_vars(m) == length(plan.variables)
                @test LS.length_cons(m) == length(instance.constraints)
                witness = [case.assignment[name] for name in plan.variables]
                @test LS.compute_costs(m, witness, nothing) == 0.0
                for values in Iterators.product(plan.values...)
                    assignment = assignment_dict(plan.variables, values)
                    expected = plan.feasible(assignment)
                    cost = LS.compute_costs(m, collect(values), nothing)
                    @test iszero(cost) == expected
                    checked[] += 1
                end
            end
        end
    end
    @test checked[] > 0
    return checked[]
end

@test test_core_variants() == 2766

@testset "Domain storage is independent of search-space size" begin
    vars = [XCSP3.IntegerVariable("x$i", [0, 1]) for i in 1:80]
    instance = XCSP3.Instance(; type = "CSP", variables = vars)
    @test LS.length_vars(LS.model(instance; max_domain_values = 160)) == 80
    @test_throws ArgumentError LS.model(instance; max_domain_values = 159)
    @test_throws ArgumentError LS.model(instance; max_assignments = 1000)
end

end
