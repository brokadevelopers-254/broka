import Image from 'next/image'
import type { Metadata } from 'next'
import styles from './preview.module.css'

const LIVE = 'https://broka.co.ke/store/arnx'

const sampleCategories = [
  { name: 'Phones', image: '/store-assets/category-art/electronics/phones.webp' },
  { name: 'Audio', image: '/store-assets/category-art/electronics/audio.webp' },
  { name: 'Computing', image: '/store-assets/category-art/electronics/laptops-tablets.webp' },
  { name: 'Accessories', image: '/store-assets/category-art/electronics/accessories.webp' },
]

const sampleProducts = [
  { name: 'Everyday Android phone', category: 'Phones', price: 'KSh 18,500', image: '/store-assets/category-art/electronics/phones.webp' },
  { name: 'Wireless headphones', category: 'Audio', price: 'KSh 4,200', image: '/store-assets/category-art/electronics/audio.webp' },
  { name: 'Work & study laptop', category: 'Computing', price: 'KSh 42,000', image: '/store-assets/category-art/electronics/laptops-tablets.webp' },
]

export const metadata: Metadata = {
  title: 'ArnX Storefront Preview | BROKA',
  description: 'A homepage design preview based on the current ArnX storefront record.',
}

function Icon({ name, size = 20 }: { name: 'search' | 'cart' | 'more' | 'grid' | 'shield' | 'arrow' | 'pin' | 'clock' | 'truck' | 'chat' | 'home' | 'bookmark' | 'close'; size?: number }) {
  const common = { width: size, height: size, viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', strokeWidth: 1.8, strokeLinecap: 'round' as const, strokeLinejoin: 'round' as const, 'aria-hidden': true as const }
  const paths = {
    search: <><circle cx="10.8" cy="10.8" r="6.8"/><path d="m16 16 4.2 4.2"/></>,
    cart: <><path d="M3 4h2l2.3 11h10.9l2.2-8H6"/><circle cx="9" cy="19" r="1.2"/><circle cx="17" cy="19" r="1.2"/></>,
    more: <><circle cx="12" cy="5" r="1"/><circle cx="12" cy="12" r="1"/><circle cx="12" cy="19" r="1"/></>,
    grid: <><rect x="3.5" y="3.5" width="7" height="7" rx="1.5"/><rect x="13.5" y="3.5" width="7" height="7" rx="1.5"/><rect x="3.5" y="13.5" width="7" height="7" rx="1.5"/><rect x="13.5" y="13.5" width="7" height="7" rx="1.5"/></>,
    shield: <><path d="M12 3 20 6v5.2c0 4.9-3.2 8.2-8 9.8-4.8-1.6-8-4.9-8-9.8V6l8-3Z"/><path d="m8.5 12 2.2 2.2 4.8-4.8"/></>,
    arrow: <><path d="M4 12h15"/><path d="m13 6 6 6-6 6"/></>,
    pin: <><path d="M20 10c0 5-8 11-8 11S4 15 4 10a8 8 0 1 1 16 0Z"/><circle cx="12" cy="10" r="2.5"/></>,
    clock: <><circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/></>,
    truck: <><path d="M3 6h11v11H3zM14 10h4l3 3v4h-7"/><circle cx="7" cy="19" r="1.5"/><circle cx="18" cy="19" r="1.5"/></>,
    chat: <><path d="M20 11.5a7.5 7.5 0 0 1-8 7.5 8 8 0 0 1-3.4-.7L4 20l1.4-3.7A7 7 0 0 1 4 11.5 7.5 7.5 0 0 1 12 4a7.5 7.5 0 0 1 8 7.5Z"/><path d="M8 11h8M8 14h5"/></>,
    home: <><path d="m3 10 9-7 9 7"/><path d="M5.5 9v11h13V9M9.5 20v-6h5v6"/></>,
    bookmark: <><path d="M6 4.5A1.5 1.5 0 0 1 7.5 3h9A1.5 1.5 0 0 1 18 4.5V21l-6-3.5L6 21V4.5Z"/><path d="M9 7h6"/></>,
    close: <><path d="m6 6 12 12M18 6 6 18"/></>,
  }
  return <svg {...common}>{paths[name]}</svg>
}

export default function ArnXPreview() {
  return (
    <main className={styles.page}>
      <div className={styles.previewNotice}><span /> DESIGN PREVIEW <b>·</b> ARN X STORE <b>·</b> SAMPLE CATALOGUE ONLY</div>
      <div className={styles.shell}>
        <header className={styles.header}>
          <a href="#home" className={styles.identity} aria-label="ArnX store home">
            <Image src="/store-assets/logo.png" alt="BROKA" width={46} height={46} className={styles.logo} priority />
            <span><strong>ArnX</strong><small>ELECTRONICS <b>·</b> KASARANI, NAIROBI</small></span>
          </a>
          <div className={styles.headerActions}>
            <a href={`${LIVE}/shop`} className={styles.iconButton} aria-label="Browse ArnX electronics"><Icon name="search" size={20}/></a>
            <a href={`${LIVE}/cart`} className={styles.iconButton} aria-label="Open cart"><Icon name="cart" size={20}/></a>
            <a href={`${LIVE}/about`} className={`${styles.iconButton} ${styles.moreButton}`} aria-label="Store details"><Icon name="more" size={20}/></a>
          </div>
        </header>

        <section className={styles.hero} id="home" aria-labelledby="hero-title">
          <div className={styles.heroCopy}>
            <p className={styles.eyebrow}><span className={styles.liveDot}/><span>ELECTRONICS STORE <i>·</i> ON BROKA</span></p>
            <h1 id="hero-title">ArnX</h1>
            <p className={styles.place}><Icon name="pin" size={16}/> Kasarani, Nairobi</p>
            <p className={styles.heroLead}>Looking for something specific? Ask ArnX what’s available, or browse the Electronics department.</p>
            <div className={styles.emptyNotice} role="note"><span className={styles.emptyMark}><Icon name="chat" size={14}/></span><span><strong>Preview includes sample listings</strong><small>ArnX’s real catalogue is currently empty.</small></span></div>
            <div className={styles.heroActions}>
              <a href={`${LIVE}/messages`} className={styles.primaryButton}>Message ArnX <Icon name="arrow" size={17}/></a>
              <a href={`${LIVE}/shop?category=Electronics`} className={styles.secondaryButton}>Browse Electronics</a>
            </div>
            <p className={styles.hours}><Icon name="clock" size={14}/> Closed now <span>·</span> Opens 08:00</p>
          </div>
          <figure className={styles.coverCard}>
            <Image src="/store-assets/arnx-preview/cover.webp" alt="ArnX store cover photo" fill sizes="(max-width: 740px) 100vw, 46vw" className={styles.coverImage} priority />
            <span className={styles.coverTint}/>
            <figcaption><span className={styles.coverDot}/><span><strong>ArnX store photo</strong><small>Cover image · not a product listing</small></span></figcaption>
          </figure>
          <div className={styles.stats} aria-label="Store details">
            <div className={styles.stat}><span className={styles.statIcon}><span className={styles.scoreRing}/></span><span><small>STORE SCORE</small><strong>7.1 <i>/10</i></strong></span></div>
            <div className={styles.stat}><span className={styles.statIcon}><Icon name="truck" size={21}/></span><span><small>DELIVERY AREA</small><strong>Nationwide</strong></span></div>
            <div className={styles.stat}><span className={styles.statIcon}><Icon name="pin" size={20}/></span><span><small>BASED IN</small><strong>Kasarani, Nairobi</strong></span></div>
          </div>
        </section>

        <section className={styles.section} id="shop" aria-labelledby="department-title">
          <div className={styles.sectionHeading}><div><p className={styles.sectionEyebrow}><b>01</b> SAMPLE CATEGORIES</p><h2 id="department-title">Browse Electronics</h2></div><a href={`${LIVE}/shop?category=Electronics`}>Live shop <Icon name="arrow" size={16}/></a></div>
          <div className={styles.categoryGrid} aria-label="Sample electronics categories">
            {sampleCategories.map((category) => (
              <article className={styles.categoryCard} key={category.name}>
                <Image src={category.image} alt="" width={640} height={427} className={styles.categoryImage}/>
                <span className={styles.categoryCaption}><strong>{category.name}</strong><small>Explore sample category</small></span>
              </article>
            ))}
          </div>
        </section>

        <section className={styles.section} aria-labelledby="samples-title">
          <div className={styles.sectionHeading}><div><p className={styles.sectionEyebrow}><b>02</b> FEATURED PRODUCTS · DEMO</p><h2 id="samples-title">Featured products</h2></div><span className={styles.sampleOnly}>SAMPLE DATA</span></div>
          <p className={styles.sampleDisclaimer}>The products, descriptions and prices below are fictional placeholders for design review—not ArnX inventory or offers.</p>
          <div className={styles.productGrid}>
            {sampleProducts.map((product) => (
              <article className={styles.sampleProduct} key={product.name}>
                <div className={styles.sampleProductImage}>
                  <Image src={product.image} alt="" width={640} height={427}/>
                  <span>DEMO ITEM</span>
                </div>
                <div className={styles.sampleProductBody}>
                  <small>{product.category} <i>·</i> SAMPLE</small>
                  <h3>{product.name}</h3>
                  <strong>{product.price}</strong>
                  <p>Fictional sample · Not for sale</p>
                  <button className={styles.sampleCta} type="button" disabled aria-label={`${product.name} demo only; not for sale`}>Add to cart · Demo</button>
                </div>
              </article>
            ))}
          </div>
        </section>

        <section className={styles.paymentCard} aria-labelledby="pay-title">
          <div className={styles.paymentLead}><span className={styles.shield}><Icon name="shield" size={27}/></span><div><p className={styles.sectionEyebrow}>BEFORE YOU PAY</p><h2 id="pay-title">Know how payment works.</h2><p>BROKA doesn’t hold payments. Pay through an independent escrow service, or by M-Pesa once you have the item.</p></div></div>
          <div className={styles.paymentRules}><div><b>01</b><span>See the item before any money moves.</span></div><div><b>02</b><span>Agree delivery directly with the store.</span></div><div><b>03</b><span>Never send a deposit to “hold” an item.</span></div></div>
          <a href={`${LIVE}/about#safety-title`} className={styles.paymentLink}>Escrow services &amp; safety <Icon name="arrow" size={15}/></a>
        </section>

        <section className={styles.storeNote} id="about">
          <div className={styles.storeNoteMark}><Image src="/store-assets/logo.png" alt="" width={48} height={48}/></div>
          <div className={styles.storeInfo}><p className={styles.noteLabel}>A NOTE FROM THE SHOP</p><h2>About ArnX</h2><p>An Electronics store in Kasarani, Nairobi.</p><div className={styles.factPills}><span><Icon name="pin" size={14}/> Kasarani, Nairobi</span><span><Icon name="truck" size={14}/> Delivers nationwide</span></div></div>
          <a href={`${LIVE}/about`} className={styles.secondaryButton}>Store details <Icon name="arrow" size={16}/></a>
        </section>

        <footer className={styles.footer}><span>Preview based on the current ArnX storefront record.</span><a href="https://broka.co.ke/">Powered by <b>BROKA</b></a></footer>
      </div>

      <nav className={styles.bottomNav} aria-label="Store navigation">
        <a href="#home" className={styles.active}><Icon name="home" size={20}/><span>Home</span></a>
        <a href={`${LIVE}/shop`}><Icon name="grid" size={20}/><span>Shop</span></a>
        <a href={`${LIVE}/messages`}><Icon name="chat" size={20}/><span>Messages</span></a>
        <a href={`${LIVE}/cart`}><Icon name="cart" size={20}/><span>Cart</span></a>
        <a href="https://broka.co.ke/store/orders"><Icon name="bookmark" size={20}/><span>Orders</span></a>
      </nav>
    </main>
  )
}
