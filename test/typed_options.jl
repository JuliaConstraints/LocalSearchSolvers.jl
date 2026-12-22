@testset "Typed option consumers preserve developer configuration and legacy access" begin
    for mode in (:silent, :minimal, :full)
        options = LS.Options(;
            log_mode = mode, log_to_file = false, log_file = "", progress_mode = :none,
            show_sub_progress = true, show_remote_progress = false, progress_update_interval = 0.25)
        @test @inferred(LS.get_option(options, Val(:log_mode))) == mode
        @test LS.get_option(options, "log_mode") == LS.get_option(options, :log_mode) ==
              mode
        config = @inferred LS.create_logger_config_from_options(options)
        logger = @inferred LS.create_logger_from_options(options)
        @test config.log_mode == logger.config.log_mode == mode
        @test config.update_interval == logger.config.update_interval == 0.25
        @test config.show_sub_progress && !config.show_remote_progress
        @test config.destinations == (mode == :silent ? Symbol[] : [:console])
        tracker = LS.create_progress_tracker_from_options(options)
        @test tracker.mode == LS.NONE && tracker.progress === nothing
        LS.set_option!(options, "log_mode", :silent)
        @test LS.get_option(options, Val(:log_mode)) == :silent
        LS.set_option!(options, Val(:log_mode), mode)
        @test LS.get_option(options, "log_mode") == mode
    end
end
