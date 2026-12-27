module XCSP3RealTests

using Test, XCSP3, LocalSearchSolvers

const LS = LocalSearchSolvers

function fixture(variables, constraints = ""; type = "NCSP", objectives = "")
    return XCSP3.parse_instance("""
        <instance format="XCSP3" type="$type"><variables>$variables</variables>
          <constraints>$constraints</constraints>$objectives</instance>
        """)
end

function check_points(instance, model, names, points)
    for point in points
        values = Any[point...]
        assignment = Dict(name => value for (name, value) in zip(names, point))
        expected = XCSP3.verify_real_solution(instance, assignment).feasible
        cost = LS.compute_costs(model, values, nothing)
        @test iszero(cost) == expected
        expected || @test cost > 0.0
    end
end

@testset "XCSP3 real native models" begin
    @testset "exact open and closed rational domains" begin
        instance = fixture("""
            <var id="x" type="real">]1/3,1]</var>
            <var id="y" type="real">[0,1]</var>
            """, "<intension>eq(add(x,y),1)</intension>")
        model = LS.model(instance)
        @test LS.length_vars(model) == 2
        @test LS.is_sat(model)
        x = LS.get_variable(model, 1)
        @test !(1 // 3 in x)
        @test 1 // 2 in x
        @test 1 in x
        check_points(instance,
            model,
            ("x", "y"),
            (
                (1 // 2, 1 // 2),
                (1 // 3, 2 // 3),
                (1, 0),
                (1 // 2, 1 // 4),
                (0, 1),
                (2, -1)
            ))
    end

    @testset "strict rows and alternative branches" begin
        instance = fixture("<var id=\"x\" type=\"real\">[0,2]</var>",
            "<intension>or(lt(x,1/3),gt(x,2/3))</intension>")
        model = LS.model(instance)
        check_points(
            instance, model, ("x",), (
                (0,), (1 // 3,), (1 // 2,), (2 // 3,), (1,), (2,)
            ))
    end

    @testset "numeric underflow cannot create a solution" begin
        tiny = 1 // (big(10)^1000)
        instance = fixture("<var id=\"x\" type=\"real\">[0,1]</var>",
            "<intension>eq(x,0)</intension>")
        model = LS.model(instance)
        @test Float64(tiny) == 0.0
        @test !XCSP3.verify_real_solution(instance, Dict("x" => tiny)).feasible
        @test LS.compute_costs(model, Any[tiny], nothing) > 0.0
        @test LS.compute_costs(model, Any[NaN], nothing) > 0.0
        @test LS.compute_costs(model, Any[Inf], nothing) > 0.0

        strict = fixture("<var id=\"x\" type=\"real\">[0,1]</var>",
            "<intension>lt(x,1)</intension>")
        strict_model = LS.model(strict)
        @test LS.compute_costs(strict_model, Any[1], nothing) > 0.0
        @test LS.compute_costs(strict_model, Any[1 // 2], nothing) == 0.0
    end

    @testset "finite integer components remain exact" begin
        instance = fixture(
            """
<var id="x" type="real">[0,2]</var><var id="i">0..2</var>
""", "<intension>eq(x,i)</intension>")
        model = LS.model(instance)
        check_points(
            instance, model, ("x", "i"), (
                (1, 1), (1 // 2, 1 // 2), (1 // 2, 1), (3, 3)
            ))
    end

    @testset "unsupported forms and budgets are rejected" begin
        unbounded = fixture("<var id=\"x\" type=\"real\">]-infinity,1]</var>")
        @test_throws ArgumentError LS.model(unbounded)

        non_affine = fixture("<var id=\"x\" type=\"real\">[0,1]</var>",
            "<intension>eq(pow(x,2),1)</intension>")
        @test_throws ArgumentError LS.model(non_affine)

        optimization = fixture("<var id=\"x\" type=\"real\">[0,1]</var>";
            type = "NCOP", objectives = "<objectives><minimize>x</minimize></objectives>")
        @test_throws ArgumentError LS.model(optimization)

        two_variables = fixture("""
            <var id="x" type="real">[0,1]</var><var id="y" type="real">[0,1]</var>
            """)
        @test_throws ArgumentError LS.model(two_variables; max_variables = 1)
    end
end

end
