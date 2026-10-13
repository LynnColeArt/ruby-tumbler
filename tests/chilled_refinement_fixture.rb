module ChilledRefinement
  refine String do
    def *(count)
      'refined'
    end
  end
end
using ChilledRefinement
class RefinedRepetition
  def repeat(count)
    '  ' * count
  end
end
