defmodule Crew.Repo.Migrations.AddVmStalledFlows do
  use Ecto.Migration

  # TCP flows a mac-vz box reset in the VM because their bytes had stopped
  # moving (§14.3), and when it reported them. Almost always none, so the
  # box page's sum reads only the rest.
  def change do
    alter table(:vms) do
      add :stalled_flows, :integer, null: false, default: 0
      add :stalled_at, :utc_datetime_usec
    end

    create index(:vms, [:box_id, :stalled_at],
             where: "stalled_at IS NOT NULL",
             name: :vms_stalled_at_index
           )
  end
end
