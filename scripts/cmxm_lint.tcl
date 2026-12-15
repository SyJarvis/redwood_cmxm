new_project cmxm_lint -force
set_option top cmxm_top
set_option enableSV09 yes
set_option language_mode mixed
read_file -type sourcelist cmxm_lint.f
current_methodology $SPYGLASS_HOME/GuideWare/latest/block/rtl_handoff
current_goal lint/lint_rtl
run_goal
exit
