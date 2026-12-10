%{
  configs: [
    %{
      name: "default",
      strict: true,
      checks: %{
        disabled: [
          # This library reads metadata in its own handler; what the console
          # formatter is configured to print says nothing about it.
          {Credo.Check.Warning.MissedMetadataKeyInLoggerConfig, []}
        ]
      }
    }
  ]
}
