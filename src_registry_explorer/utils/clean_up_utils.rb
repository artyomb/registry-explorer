require_relative 'file_utils'

def clean_up_image_tag(repo, tag, conditions)
  result = CachesManager.runtime.maintenance.clean_tags([[repo, tag]], conditions)
  "#{result[:indexes]} were deleted.\n0 errors"
end
