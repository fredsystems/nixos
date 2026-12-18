# Vacation: the house mode for a long absence (./house-mode.nix).
# agent-docs/plans/PLAN_15_VACATION_MODE.md.
#
# The house is empty but for the cat (owner, 2026-12-18). Chosen by hand;
# arriving home ends it.
#
# - binary_sensor.vacation_mode is the mode as a binary sensor, which Home
#   Assistant's Prometheus exporter can export (it has no input_select
#   handler). Alertmanager's vacation mute reads it
#   (modules/monitoring/master/alert-rules/meta-alerts.yaml).
# - input_datetime.vacation_return is when the owner expects to be back.
#   It does not end Vacation.
_: {
  services.home-assistant.config = {
    template = [
      {
        binary_sensor = [
          {
            name = "Vacation mode";
            unique_id = "vacation_mode";
            icon = "mdi:bag-suitcase";
            state = "{{ is_state('input_select.house_mode', 'Vacation') }}";
          }
        ];
      }
    ];

    # No `initial`, so it survives a restart.
    input_datetime.vacation_return = {
      name = "Back from vacation";
      icon = "mdi:airplane-landing";
      has_date = true;
      has_time = true;
    };
  };
}
