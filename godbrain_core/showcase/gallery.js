'use strict';
const node=(tag,text,className)=>{const value=document.createElement(tag);if(text!==undefined)value.textContent=text;if(className)value.className=className;return value};
const container=document.getElementById('projects'),status=document.getElementById('status'),viewer=document.getElementById('viewer');
let projects=[];
const projectOrder=new Map([['shared-memory',0],['remote-control',1],['command-center',2],['desk-palette',3],['workspace',4],['clipshare',5],['reclaim11',Number.MAX_SAFE_INTEGER]]);
const projectMeta=new Map([
  ['shared-memory',{chips:['100% Local MongoDB','Any Model / CLI','Zero Lock-In'],caseStudy:'/case-studies/shared-ai-memory/'}],
  ['remote-control',{chips:['$0 / Month','Win / Mac / Linux','iOS + Android'],caseStudy:'/case-studies/pocket-remote-control/'}],
  ['command-center',{chips:['Native Win32 / C++','Dell + Samsung DDC','Voice + Layouts'],caseStudy:null}],
  ['desk-palette',{chips:['0.0 MB VRAM','Native Win32 / GDI','Everything + DDC + Vault'],caseStudy:null}],
  ['workspace',{chips:['7 Knowledge Shelves','Mind-Map UI','Local Assistant'],caseStudy:'/case-studies/shared-ai-memory/'}],
  ['clipshare',{chips:['Native Intake','CPU FFmpeg','Revocable Links'],caseStudy:null}],
  ['reclaim11',{chips:['Beginner + Pro UI','Preflight Gates','Rollback Safe'],caseStudy:null}]
]);
function link(text,value){
  if(value.startsWith('/')){const a=node('a',text);a.href=value;return a}
  const url=new URL(value);
  if(url.protocol!=='https:'||url.username||url.password)throw new Error('Invalid project link');
  const a=node('a',text);a.href=url.href;a.rel='noopener noreferrer';return a;
}
function imageUrl(project,image){
  if(!/^[a-z][a-z0-9-]{0,47}$/.test(project.id)||!/^[A-Z][A-Z0-9_]{0,47}$/.test(image.id)||!/^[a-f0-9]{64}$/.test(image.sha256)||
    !['webp','png'].some(ext=>image.path===`assets/${project.id}/${image.id}.${ext}`))throw new Error('Invalid image reference');
  return `./${image.path}?v=${image.sha256}`;
}
function render(){
  const query=document.getElementById('search').value.toLowerCase().trim();
  const visible=projects.filter(p=>`${p.title} ${p.description} ${p.images.map(image=>image.description).join(' ')}`.toLowerCase().includes(query));
  container.replaceChildren();
  for(const project of visible){
    const article=node('article');
    const meta=projectMeta.get(project.id);
    article.append(node('h2',project.title));
    if(meta?.chips?.length){
      const chips=node('div',undefined,'chips');
      for(const c of meta.chips)chips.append(node('span',c,'chip'));
      article.append(chips);
    }
    article.append(node('p',project.description));
    const shots=node('div',undefined,'shots');
    for(const image of project.images){
      const figure=node('figure'),button=node('button'),img=node('img'),url=imageUrl(project,image);
      button.type='button';button.setAttribute('aria-label',`Enlarge ${image.description}`);
      img.src=url;img.alt=image.description;img.width=image.width;img.height=image.height;img.loading='lazy';button.append(img);
      button.addEventListener('click',()=>{
        document.getElementById('viewer-title').textContent=project.title;
        const full=document.getElementById('full-image');full.src=url;full.alt=image.description;
        document.getElementById('caption').textContent=image.description;
        viewer.showModal();
      });
      figure.append(button,node('figcaption',image.description));shots.append(figure);
    }
    const nav=node('nav');nav.setAttribute('aria-label',`${project.title} links`);
    if(meta?.caseStudy)nav.append(link('Read Case Study →',meta.caseStudy));
    nav.append(link('Source / Repo',project.source_url));
    if(project.url!==project.source_url)nav.append(link('Documentation',project.url));
    article.append(shots,nav);container.append(article);
  }
  status.textContent=`${visible.length} project${visible.length===1?'':'s'} / ${visible.reduce((sum,p)=>sum+p.images.length,0)} visuals`;
}
document.getElementById('search').addEventListener('input',render);
document.getElementById('close').addEventListener('click',()=>viewer.close());
fetch('./catalog.json',{cache:'no-store'}).then(response=>{if(!response.ok)throw new Error(`Catalog HTTP ${response.status}`);return response.json()}).then(data=>{
  if(data.schema_version!==1||!Array.isArray(data.projects))throw new Error('Invalid project catalog');
  projects=[...data.projects].sort((a,b)=>(projectOrder.get(a.id)??9)-(projectOrder.get(b.id)??9));render();
}).catch(error=>{status.textContent=`Showcase unavailable: ${error.message}`;status.setAttribute('role','alert')});