.PHONY: help vm vm-ssh vm-stop vm-status vm-destroy

help:
	@bash vm.sh help

vm:
	@bash vm.sh start

vm-ssh vm-stop vm-status vm-destroy:
	@bash vm.sh $(@:vm-%=%)
