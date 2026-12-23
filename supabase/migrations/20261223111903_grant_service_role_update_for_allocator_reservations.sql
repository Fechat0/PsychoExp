-- The allocator refreshes the lease timestamp on an existing unsubmitted reservation
-- and synchronizes a submitted row if its ledger entry needs repair.
GRANT UPDATE ON TABLE private.participant_group_assignments TO service_role;
