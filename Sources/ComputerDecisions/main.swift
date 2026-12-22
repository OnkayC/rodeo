#if os(macOS) && arch(arm64)
    import Decisions

    await Decisions.ComputerDecisions.main()
#else
    #error("computer-decisions requires macOS on Apple silicon.")
#endif
