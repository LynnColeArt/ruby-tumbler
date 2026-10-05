# frozen_string_literal: true
module Tumbler
  # Recognize a consumed append expression with no callbacks in its loop. All
  # fallback checks precede writes; after a write only success/error is allowed.
  class OwnedWriter
    attr_reader :dependencies, :mask
    def initialize(method)
      @eligible=false;@dependencies=[method[:name]];@mask=0
      return unless method[:parameters].length==3
      response,destination,limit=method[:parameters]
      statements=OwnedConsumer.sequence(method[:body])
      return unless statements.length==4
      body_write,index_write,loop_node,result=statements
      return unless [body_write,index_write].all? { |n| n && n[:op]=='write' }
      body,index=[body_write,index_write].map { |n| n[:name] }
      return unless [response,destination,limit,body,index].uniq.length==5
      get=OwnedConsumer.one(body_write[:value])
      return unless OwnedConsumer.send?(get,'[]',1) && OwnedConsumer.read?(get[:receiver],response) && OwnedConsumer.integer?(get[:arguments][0],2)
      return unless OwnedConsumer.integer?(OwnedConsumer.one(index_write[:value]),0)
      return unless loop_node && loop_node[:op]=='while' && OwnedConsumer.read?(OwnedConsumer.one(result),destination)
      condition=loop_node[:condition]
      return unless condition[:op]=='logical' && condition[:kind]=='and'
      left,right=condition.values_at(:left,:right)
      return unless OwnedConsumer.send?(left,'<',1) && OwnedConsumer.read?(left[:receiver],index) && OwnedConsumer.send?(right,'<',1) && OwnedConsumer.read?(right[:receiver],index) && OwnedConsumer.read?(right[:arguments][0],limit)
      size=left[:arguments][0]
      return unless (OwnedConsumer.send?(size,'size',0) || OwnedConsumer.send?(size,'length',0)) && OwnedConsumer.read?(size[:receiver],body)
      writes=OwnedConsumer.sequence(loop_node[:body])
      return unless writes.length==2
      append,increment_write=writes
      append=OwnedConsumer.one(append)
      return unless OwnedConsumer.send?(append,'<<',1) && OwnedConsumer.read?(append[:receiver],destination)
      chunk=append[:arguments][0]
      return unless OwnedConsumer.send?(chunk,'[]',1) && OwnedConsumer.read?(chunk[:receiver],body) && OwnedConsumer.read?(chunk[:arguments][0],index)
      return unless increment_write[:op]=='write' && increment_write[:name]==index
      increment=OwnedConsumer.one(increment_write[:value])
      return unless OwnedConsumer.send?(increment,'+',1) && OwnedConsumer.read?(increment[:receiver],index) && OwnedConsumer.integer?(increment[:arguments][0],1)
      @mask=[0,3,11,size[:name]=='size'?13:27,29].sum { |bit| 1<<bit }
      @eligible=true
    end
    def eligible? = @eligible
    def c(index)
      <<~C
        static int owned_writer_#{index}(RTState *state,RTValue *arguments,RTValue *result) {
          if(!rt_value_kind(arguments[0],RT_ARRAY) || !rt_value_kind(arguments[1],RT_STRING) || !rt_small(arguments[2]))return 0;
          RTObject *response=(RTObject *)arguments[0],*destination=(RTObject *)arguments[1];
          if(response->length<3 || !rt_value_kind(response->as.cells.items[2],RT_ARRAY) || destination->frozen)return 0;
          RTObject *body=(RTObject *)response->as.cells.items[2];
          int64_t limit=rt_unbox(arguments[2]);
          size_t count=limit<=0?0:(uint64_t)limit<body->length?(size_t)limit:body->length;
          if(count>2048)return 0;
          for(size_t i=0;i<count;++i)if(!rt_value_kind(body->as.cells.items[i],RT_STRING))return 0;
          RTRoot root={state->roots,arguments,3};state->roots=&root;
          int status=-1;
          for(size_t i=0;i<count;++i){
            if(rt_cancelled && !state->cleanup_depth){state->error=8;state->error_name=NULL;goto done;}
            RTValue chunk=body->as.cells.items[i];
            rt_string_append_parts(state,arguments[1],1,&chunk);
            if(state->error)goto done;
          }
          *result=arguments[1];state->writer_calls++;status=1;
        done:state->roots=root.previous;return status;
        }
      C
    end
  end

  class OwnedWriterFusion
    attr_reader :dependencies, :mask
    def initialize(method,methods,bytecodes,writers)
      @eligible=false
      return unless method[:parameters].length==3
      call=OwnedConsumer.one(method[:body])
      return unless local_call?(call,3) && OwnedConsumer.read?(call[:arguments][1],method[:parameters][1]) && OwnedConsumer.read?(call[:arguments][2],method[:parameters][2])
      writer_index=methods.index { |m| m[:name]==call[:name] }
      return unless writer_index && writers[writer_index].eligible?
      producer_call=call[:arguments][0]
      return unless local_call?(producer_call,1) && OwnedConsumer.read?(producer_call[:arguments][0],method[:parameters][0])
      producer_index=methods.index { |m| m[:name]==producer_call[:name] }
      return unless producer_index
      view=OwnedProducerView.new(methods[producer_index],bytecodes[producer_index],methods)
      return unless view.eligible?
      @dependencies=[method[:name]]|writers[writer_index].dependencies|view.dependencies
      @mask=writers[writer_index].mask|view.mask
      @chunks=view.chunks;@eligible=true
    end
    def local_call?(node,argc)
      node && node[:op]=='ruby_send' && %w[implicit self].include?(node[:dispatch]) && node[:arguments].length==argc && node[:keywords].empty? && !node[:context]
    end
    def eligible? = @eligible
    def c(index)
      plans=@chunks.each_with_index.map do |parts,i|
        <<~C
          RTValue parts_#{i}[]={#{parts.join(',')}};
          for(size_t p=0;p<#{parts.length};++p)if(parts_#{i}[p]==arguments[1])return 0;
          rt_string_join(state,#{parts.length},parts_#{i},1);
          if(state->error)return -1;
        C
      end
      writes=@chunks.each_with_index.map do |parts,i|
        <<~C
          if(limit>#{i}){
            if(rt_cancelled && !state->cleanup_depth){state->error=8;state->error_name=NULL;goto done;}
            rt_string_append_parts(state,arguments[1],#{parts.length},parts_#{i});
            if(state->error)goto done;
          }
        C
      end
      <<~C
        static int owned_writer_fused_#{index}(RTState *state,RTValue *arguments,RTValue *result) {
          if(!rt_value_kind(arguments[0],RT_STRING) || !rt_value_kind(arguments[1],RT_STRING) || !rt_small(arguments[2]))return 0;
          if(((RTObject *)arguments[1])->frozen || arguments[0]==arguments[1])return 0;
          #{plans.join("\n")}
          int64_t limit=rt_unbox(arguments[2]);(void)limit;
          RTRoot root={state->roots,arguments,3};state->roots=&root;
          int status=-1;
          #{writes.join("\n")}
          *result=arguments[1];state->writer_fusion_calls++;status=1;goto done;
        done:state->roots=root.previous;return status;
        }
      C
    end
  end
end
